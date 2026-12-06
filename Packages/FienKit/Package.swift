// swift-tools-version: 6.2
import PackageDescription

let grammarNames = [
    "TSSwift", "TSJavaScript", "TSTypeScript", "TSTSX", "TSPython", "TSGo", "TSRust",
    "TSJSON", "TSHTML", "TSCSS", "TSBash", "TSMarkdown", "TSMarkdownInline", "TSYAML",
    "TSTOML", "TSC",
    // Templating languages.
    "TSHTMLDjango", "TSJinja", "TSJinjaInline", "TSEmbeddedTemplate", "TSTwig", "TSBlade", "TSLiquid",
    "TSGlimmer", "TSGoTemplate",
]

/// Grammars with no external scanner.
let parserOnly: Set<String> = ["TSJSON", "TSGo", "TSC", "TSHTMLDjango", "TSEmbeddedTemplate", "TSTwig", "TSGoTemplate"]

let grammarTargets: [Target] = grammarNames.map { name in
    .target(
        name: name,
        path: "Sources/Grammars/\(name)",
        exclude: [],
        sources: ["parser.c"] + (parserOnly.contains(name) ? [] : ["scanner.c"]),
        publicHeadersPath: "include",
        cSettings: [.headerSearchPath("."), .unsafeFlags(["-w", "-O2"])]
    )
}

let strict: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "FienKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FienKit", targets: [
            "FienBuffer", "FienEditor", "FienEditorView", "FienSyntax", "FienLSP", "FienSearch",
            "FienGit", "FienTheme", "FienMarkdown", "FienSettings", "FienWorkspace", "FienTerminal",
            "FienApp", "FienIPC",
        ]),
        .library(name: "FienIPC", targets: ["FienIPC"]),
        .executable(name: "fien", targets: ["FienCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ChimeHQ/SwiftTreeSitter", from: "0.25.0"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.2.0"),
        .package(url: "https://github.com/swiftlang/swift-markdown", from: "0.7.0"),
        .package(url: "https://github.com/apple/swift-collections", from: "1.1.0"),
    ],
    targets: grammarTargets + [
        // Core text storage: persistent piece tree over mmap'd files.
        .target(name: "FienBuffer", swiftSettings: strict),
        // Editor state machine: selections, commands, display map, keymap, find.
        .target(name: "FienEditor", dependencies: ["FienBuffer"], swiftSettings: strict),
        // Tree-sitter integration.
        .target(
            name: "FienSyntax",
            dependencies: [
                "FienBuffer",
                .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter"),
            ] + grammarNames.map { .target(name: $0) },
            resources: [.copy("Resources/queries")],
            swiftSettings: strict
        ),
        .target(name: "FienTheme", swiftSettings: strict),
        .target(name: "FienSettings", swiftSettings: strict),
        .target(name: "FienSearch", swiftSettings: strict),
        .target(name: "FienGit", swiftSettings: strict),
        .target(name: "FienLSP", swiftSettings: strict),
        .target(
            name: "FienMarkdown",
            dependencies: [.product(name: "Markdown", package: "swift-markdown")],
            swiftSettings: strict
        ),
        .target(
            name: "FienTerminal",
            dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")],
            swiftSettings: strict
        ),
        // AppKit editor view: custom rendering + NSTextInputClient.
        .target(
            name: "FienEditorView",
            dependencies: ["FienBuffer", "FienEditor", "FienSyntax", "FienTheme"],
            swiftSettings: strict
        ),
        // Documents, projects, sessions, hot exit, LSP/git glue.
        .target(
            name: "FienWorkspace",
            dependencies: [
                "FienBuffer", "FienEditor", "FienEditorView", "FienSyntax", "FienLSP", "FienSearch", "FienGit",
                "FienSettings", "FienTheme",
                .product(name: "Collections", package: "swift-collections"),
            ],
            swiftSettings: strict
        ),
        // Local socket protocol shared by the app and the `fien` CLI.
        .target(name: "FienIPC", swiftSettings: strict),
        .executableTarget(name: "FienCLI", dependencies: ["FienIPC"], swiftSettings: strict),
        // Settings / keybindings / language server manager windows.
        // Theme catalog (Open VSX) and installer.
        .target(name: "FienThemeStore", dependencies: ["FienTheme"], swiftSettings: strict),
        .target(name: "FienPrefsUI", dependencies: ["FienSettings", "FienLSP", "FienTheme", "FienThemeStore"], swiftSettings: strict),
        // Completion, hover and signature help popups for the editor view.
        .target(
            name: "FienIntelUI",
            dependencies: ["FienBuffer", "FienEditor", "FienEditorView", "FienLSP", "FienTheme"],
            swiftSettings: strict
        ),
        // In-file find bar and project search panel.
        .target(
            name: "FienSearchUI",
            dependencies: ["FienBuffer", "FienEditor", "FienEditorView", "FienSearch", "FienWorkspace", "FienSettings", "FienTheme"],
            swiftSettings: strict
        ),
        // The application: windows, menus, commands, keymap, panels.
        .target(
            name: "FienApp",
            dependencies: [
                "FienBuffer", "FienEditor", "FienEditorView", "FienSyntax", "FienLSP", "FienSearch", "FienGit",
                "FienSettings", "FienTheme", "FienMarkdown", "FienTerminal", "FienWorkspace", "FienIPC",
                "FienPrefsUI", "FienIntelUI", "FienSearchUI", "FienThemeStore",
            ],
            swiftSettings: strict
        ),

        .testTarget(name: "FienBufferTests", dependencies: ["FienBuffer"]),
        .testTarget(name: "FienEditorTests", dependencies: ["FienEditor", "FienBuffer"]),
        .testTarget(name: "FienEditorViewTests", dependencies: ["FienEditorView", "FienEditor", "FienBuffer", "FienSyntax", "FienTheme"]),
        .testTarget(name: "FienSyntaxTests", dependencies: ["FienSyntax", "FienBuffer"]),
        .testTarget(name: "FienSearchTests", dependencies: ["FienSearch"]),
        .testTarget(name: "FienGitTests", dependencies: ["FienGit"]),
        .testTarget(name: "FienLSPTests", dependencies: ["FienLSP"]),
        .testTarget(name: "FienThemeTests", dependencies: ["FienTheme"]),
        .testTarget(name: "FienThemeStoreTests", dependencies: ["FienThemeStore", "FienTheme"]),
        .testTarget(name: "FienSettingsTests", dependencies: ["FienSettings"]),
        .testTarget(name: "FienMarkdownTests", dependencies: ["FienMarkdown"]),
        .testTarget(name: "FienWorkspaceTests", dependencies: ["FienWorkspace"]),
        .testTarget(name: "FienIPCTests", dependencies: ["FienIPC"]),
        .testTarget(name: "FienPrefsUITests", dependencies: ["FienPrefsUI"]),
        .testTarget(name: "FienIntelUITests", dependencies: ["FienIntelUI", "FienEditor", "FienLSP", "FienBuffer"]),
    ]
)
