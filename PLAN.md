# Fien — Architecture & Milestone Plan

Companion to [SPEC.md](SPEC.md). Swift 6 (strict concurrency), macOS 26+.

## 1. Architecture

### Repository layout
```
Fien/
  Fien.xcodeproj            App target + CLI target (thin)
  App/                      SwiftUI shell: windows, sidebar, tabs, palette, settings UI
  CLI/                      `fien` command-line tool
  Packages/FienKit/         One local Swift package, many modules (below)
  Grammars/                 Vendored Tree-sitter grammars + highlight/fold/indent queries
  Themes/                   Built-in light/dark themes
  Benchmarks/               Perf suites + fixture generators (1 KB … 4 GB files)
```

### Modules (in FienKit), bottom-up
| Module | Responsibility | Key choices |
|---|---|---|
| **FienBuffer** | Text storage, edits, snapshots, undo | A **persistent piece tree**: a B-tree of pieces over an mmap'd original file plus an append-only add buffer. Snapshots take O(1) and are immutable `Sendable` values. Line and UTF-16 indices are kept as node summaries. One type serves both 10-line and 4 GB files. |
| **FienText** | Unicode and layout model | Grapheme segmentation, column/offset maps, tab expansion, soft-wrap line breaking, bidi (via Core Text). |
| **FienRender** | Drawing the editor | Custom `NSView`. **Viewport-virtualized**: only visible lines are laid out (`CTLine` cache keyed by line+version). Draw with Core Graphics into layer-backed tiles first; move to a Metal glyph atlas only if profiling demands it. Ligatures come free through Core Text. |
| **FienEditor** | Editor state machine | Multi-selection model, commands (move, select, edit), folding, the indentation engine, bracket matching, soft wrap, scroll state. Pure logic, unit-testable without UI. |
| **FienInput** | Keyboard and text input | `NSTextInputClient` (IME, marked text, dictation), the keymap engine (JSON, chords, contexts like `when: editorFocus`), and the command registry shared by the palette, menus and keys. |
| **FienSyntax** | Tree-sitter | Incremental parsing on a background actor against buffer snapshots. Highlight, fold, indent and symbol queries. Disabled or degraded above a size threshold (e.g. 20 MB). |
| **FienLSP** | Language servers | JSON-RPC over stdio, one actor per server, incremental document sync, all v1 capabilities. **ServerManager** discovers servers on PATH and Homebrew; **Registry** (bundled JSON manifest) downloads and verifies releases into `~/Library/Application Support/Fien/servers`. |
| **FienSearch** | Find and project search | In-file: a fast literal path (SIMD memchr-style) plus regex. Project: a parallel directory walker with a `.gitignore` matcher and streaming results via `AsyncStream`. All Swift; may vendor PCRE2 if Swift Regex/ICU is too slow (benchmark in M4). |
| **FienGit** | Gutter + status | Shells out to `git` (status, `show HEAD:path`), diffs in-process (Myers/histogram), refreshes on FSEvents. No libgit2. |
| **FienTerminal** | Terminal tabs | SwiftTerm, a PTY at the project root, the user's login shell. |
| **FienMarkdown** | Preview | swift-markdown → HTML → `WKWebView`, scroll-synced, live on edit. |
| **FienTheme** | Themes | Internal theme model; importers for `.tmTheme` (plist) and VS Code JSON; scope → Tree-sitter capture mapping. |
| **FienSettings** | Config | JSON settings and keymap files with defaults → user → project layering, file watching, and a typed Swift API the SwiftUI settings window binds to. |
| **FienWorkspace** | Projects and sessions | Folder model, file tree (FSEvents), open documents, editor groups/splits, **hot exit** (journals dirty buffers' add-buffers + piece lists to App Support; restored on launch). |

### Cross-cutting decisions
- **Concurrency:** UI is `@MainActor`. Parsing, LSP, search and git run in actors working on immutable buffer snapshots, so there are no locks around text.
- **Huge files:** opened via `mmap` and never copied. The line index is built lazily in the background (the viewport shows as soon as the first screen is indexed). Tree-sitter and LSP are off above thresholds; search streams over chunks.
- **Encoding:** detect UTF-8, UTF-16 (with BOM) and Latin-1; internally index UTF-8 bytes; convert at save. Line endings preserved.
- **Commands everywhere:** every action is a registered command with an ID. Menus, the palette, keys and the CLI all dispatch through it. This is also the future plugin seam.
- **CLI:** `fien` is a small binary. It launches or activates the app via `NSWorkspace` and passes paths over a Unix domain socket. `--wait` blocks until the tab closes.
- **Distribution:** direct, non-sandboxed build first (Hardened Runtime, Developer ID later). App Store is deferred.

### Dependencies (keep minimal)
SwiftTreeSitter + grammars, SwiftTerm, swift-markdown, swift-collections. Everything else is in-house.

## 2. Milestones

Daily use starts at M8 ("full feature set first"); each milestone has hard exit criteria.

| # | Milestone | Scope | Exit criteria |
|---|---|---|---|
| **M0** | Scaffold | git repo, Xcode project, FienKit package, CI script (`xcodebuild test`), benchmark harness, fixture generator, license | Empty app window launches; tests and benchmarks run from one command |
| **M1** | Buffer | Persistent piece tree, mmap load, edits, line index, snapshots, undo/redo, encoding detection, save | Property tests vs. a naive String model; open 4 GB in <300 ms to first screen; edit anywhere in <1 ms |
| **M2** | Renderer | Viewport layout, CTLine cache, cursor and selection drawing, scrolling, soft wrap, ligatures, gutter with line numbers | Scroll 120 fps on code and on a 4 GB log; keypress→pixel <8 ms |
| **M3** | Editing & input | NSTextInputClient (IME), multi-cursor, Sublime command set, keymap engine, command palette, clipboard, drag and drop, VoiceOver basics | Japanese/Chinese IME works; Cmd+D/Cmd+Shift+L parity with Sublime; every action remappable |
| **M4** | Projects & search | Folder sidebar, tabs, split panes, Goto Anything, in-file find/replace, project search/replace, hot exit, session restore, `fien` CLI | Search a Linux-kernel-sized repo comparable to ripgrep (within ~2×); kill -9 and lose nothing |
| **M5** | Syntax | Tree-sitter for the 5 core languages + Markdown/JSON/HTML/CSS/YAML/TOML/shell, folding, auto-indent, symbols, bracket matching, word completion | Highlighting stays in sync while typing in a 50k-line file without frame drops |
| **M6** | LSP | Client, all v1 features, diagnostics UI, LSP manager GUI (discover + one-click install) | Swift/TS/Python/Go/Rust: completion, go-to-def, rename and diagnostics work end to end |
| **M7** | Dev workflow | Git gutter and status, terminal panel, Markdown highlighting and preview, spell check | Edit Fien's own code in Fien with git and terminal inside |
| **M8** | Polish → daily driver | Theme import, light/dark, Liquid Glass chrome, settings window synced with JSON, menus, performance and crash pass | You switch to Fien full time |

### Early risk spikes (during M1–M2, before committing fully)
1. **IME + custom view prototype:** confirm `NSTextInputClient` with marked text on our renderer.
2. **4 GB scroll prototype:** confirm the mmap + lazy line index + viewport approach holds 120 fps.
3. **Regex speed:** benchmark Swift Regex vs. NSRegularExpression vs. vendored PCRE2 on big inputs.

## 2a. As built (deviations from the plan above)
Recorded after implementing M0–M8. Where this list and §1 disagree, this list describes the code.

- **Module merges.** FienText was folded into FienEditor. FienRender and FienInput were merged into one module, **FienEditorView**, because the view, layout cache and `NSTextInputClient` share too much state to split cleanly.
- **New modules.** **FienApp** holds the app shell: windows, menus, commands, palette, sidebar, tabs, panels and session restore. `App/main.swift` only calls `AppController.runApplication()`. Also new:
  - **FienPrefsUI**: the Settings window.
  - **FienIntelUI**: completion, hover and signature-help popups.
  - **FienSearchUI**: the find bar and Find in Files.
  - **FienIPC**: the CLI ↔ app socket protocol, a separate library product so the CLI links nothing else.
- **CLI.** The source is `Packages/FienKit/Sources/FienCLI`. The Xcode target is named `fien-cli` and its product is `fien`, installed at `Fien.app/Contents/SharedSupport/bin/fien`. The macOS filesystem is case-insensitive, so the CLI can't share a name or folder with `Fien`. *Install Command Line Tool* symlinks it into `/usr/local/bin` or `~/.local/bin`.
- **Build.** XcodeGen (`project.yml`) plus `scripts/build.sh`. Xcode needs `-skipPackagePluginValidation -skipMacroValidation`, and `SWIFT_ENABLE_EXPLICIT_MODULES = NO` because explicit modules failed to resolve modules intermittently.
- **Multi-folder projects.** A window can hold several top-level folders (*File › Add Folder to Project…*, dragging a folder onto the sidebar, or `fien -a <dir>`). Each folder gets its own sidebar section with its git branch and badges. Goto Anything, Find in Files and the LSP `workspaceFolders` cover every folder, and the folders are saved with the session. The first folder is the primary one: it sets the window title, the terminal's working directory and the LSP root.
- **Vertical space.** The window has no toolbar. The tab row (34pt) shares the title bar strip with the traffic lights, with a sidebar toggle at its start and a draggable gap at its end. The sidebar is a plain resizable split rather than `NavigationSplitView`, because that one forces a toolbar. The find bar floats over the editor's top-right. The status bar is replaced by a floating capsule at the editor's bottom-right: it shows caret position, language and problems, nearly vanishes while you type, and expands to the full status on hover. The editor gets everything below the 34pt tab row.
- **Tabs and sidebar placement.** Tabs default to a vertical list on the left. `tab_placement` can be `left`, `right`, `top` or `bottom`, and `sidebar_position` can be `left` or `right`; both are under Settings › Appearance › Layout. Whatever sits at the window's top-left holds the traffic lights. When nothing does (tabs at the bottom or right, with no left sidebar showing), a 28pt title strip appears. Horizontal tabs size to their titles. The sidebar no longer lists open files.
- **Settings is a tab.** ⌘, opens Settings as a tab in the active window (or switches to it if open); ⌘W closes it like any tab. `Document.kind` marks such non-text tabs: they have no editor view, are skipped by text commands and are not saved in the session. ⌘W in any non-editor window closes that window instead of a tab behind it.
- **Vertical tab width** fits the longest tab title, between 112 and 240pt. Dragging the divider fixes a width; double-clicking the divider returns to automatic.
- **Terminals are editor tabs.** There is no terminal panel. "Terminal: Open Terminal" (⌃`) goes to an existing terminal tab or opens one; from a terminal tab it returns to the last file. "Terminal: New Terminal" always opens another ("Terminal 2", …). Closing the tab ends the shell; when the shell exits, its tab closes. Terminal tabs are not restored with the session. The bottom panel now holds only Find in Files, Problems and Output.
- **Theme gallery.** Settings ▸ Themes browses the Themes category of Open VSX, the open registry for VS Code extensions. Each card draws a code sample in the theme itself, from the package downloaded on demand and cached in `~/Library/Caches/Fien/ThemeStore`. Clicking a card previews it live on every window; the preview bar offers "Use for Dark/Light Mode" and, for packs with both kinds, both at once. Installed shows packages and theme files, with updates and removal. Dropping `.vsix`, `.json`, `.tmTheme` or `.sublime-color-scheme` files anywhere on the page imports them. "Theme: Select or Browse Themes…" in the palette previews each theme as you move through the list and adds Open VSX results while you type. Packages go into `Themes/<publisher.name>/` with a `fien-package.json`; only theme files are copied and no extension code runs. Loaders follow VS Code `include` chains and `tokenColors` files, and read Sublime color schemes with variables and `color()` adjusters. Window chrome follows the theme's light or dark kind. `FIEN_NETWORK_TESTS=1 swift test --filter PopularThemes` checks the 20 most popular packages.
- **Interface font.** `ui_font_family` and `ui_font_size` (Settings ▸ Appearance ▸ Interface Font) set the font of the sidebar, tabs, palette, status and find bar. Interface sizes are designed at 13pt and scale with the setting. Code snippets in search results stay monospaced. Fonts are resolved through AppKit (SwiftUI's family lookup misses fonts such as Nerd Fonts), and changes apply live. `sidebar_row_height` (16–44, default 24; Compact, Regular and Roomy presets) sets the height of sidebar rows. The sidebar uses a plain list because the native sidebar list style enforces its own minimum row height.
- **GitHub themes by default.** Fien ships GitHub Light Default and GitHub Dark Default (from the MIT-licensed `GitHub.github-vscode-theme`) and has no theme of its own; the old names "Fien Dark" and "Fien Light" resolve to them. Window chrome (sidebar, tab bar, tabs, panels, borders) uses a theme's VS Code workbench colors when it defines them, otherwise shades derived from the editor background. Tabs default to the top.
- **Performance.** Row layouts are cached by content, not line number, so typing rebuilds only the edited row. Drawing is limited to the dirty rect. Fold lookups are binary searches. Completion filters once per keystroke and narrows from the previous matches. Only the view that shows the document re-renders while typing. File events update the Goto Anything index and sidebar incrementally. Git reads HEAD from files, re-runs `git show` only when HEAD moves, and runs at most 3 processes at utility priority. Language servers are shared per root across windows and stop after 60s idle. Settings pages are built once and kept, so switching back is a view swap; the font lists and user themes load in the background when Settings opens (debug hook `prefs_tab:<page>` times a switch).
- **Fold on open.** `fold_on_open` (default `"none"`; Settings ▸ Editor ▸ Folding When a File Opens) takes `"imports"`, `"comments"`, `"level_1"`–`"level_3"`, `"all"` or a list, and works in `"[lang]"` blocks. Import blocks are found by per-language line prefixes with bracket and `\` continuations; comments means the header comment (2+ lines, after a shebang; Python module docstrings) and comment runs of 4+ lines. Lines with carets, and the target of an open-at-line, stay visible. Folds you change are remembered per file (up to 300 closed files, while the line count matches) and saved with the session; untouched automatic folds are not stored. Files over 200,000 lines and memory-mapped files are never folded automatically.
- **Debug aid.** Debug builds only: `FIEN_DEBUG_COMMANDS="cmd1;cmd2"` runs palette commands one per second after launch. `FIEN_SUPPORT_DIR=<dir>` uses a separate settings, keymap, theme and session folder. The pseudo-command `debug_dump` logs open tabs, view frames, occlusion state and terminal text to stderr.
- **Known limitations in v1:**
  - Very long rows are truncated for display at 24 KB.
  - Soft wrap is off for files over 2M lines.
  - Regex search is capped at 256 MB per file.
  - IME marked text works on the primary caret only.
  - Snippet tab-stops are inserted, but you can't Tab between them.
  - The key-bindings UI is read-only; edit `keymap.json` instead.

## 2b. Git client (agreed 2026-12-06)

Scope: the everyday loop (review, stage, commit, push/pull/fetch, branches, file history), quiet
and native like the rest of the sidebar. Rebase, stash management, conflicts stay in the terminal.

- **Changes view** replaces the file tree via a Files / Changes toggle at the top of the sidebar
  (⌃⇧G, "Show Changes"). One collapsible section per repository: branch, ↑ahead ↓behind, Fetch /
  Pull / Push buttons; a commit box (⌘↩ commits, Amend toggle, 50/72 subject hint); Staged and
  Changes lists with M/A/D/R/U/? letters; stage, unstage, discard per file. Clicking a file opens
  its diff, double-click opens the file.
- **Discard** is permanent behind a confirmation dialog.
- **Side-by-side diff tab**: old | new with aligned rows, syntax colours, unchanged runs folded
  (click to expand). Working tree vs index for unstaged files, index vs HEAD for staged, parent vs
  commit for history. Per-hunk Stage / Unstage / Revert, and the same for selected lines.
  Refreshes when the file or index changes.
- **Branches**: click the branch in the status bar (or "Switch Branch…") for a fuzzy picker of
  local then remote branches plus "Create Branch…". If local changes block the switch, offer to
  stash them and switch.
- **Sync**: explicit Fetch / Pull / Push only (no background network). Push sets the upstream
  the first time. Auth is git's (SSH agent, credential helper); Fien never asks for passwords.
- **File history**: a picker of commits that touched the file (`log --follow`); picking one opens
  that commit's diff for the file, read-only.
- **Engine**: the git CLI through `GitRunner` (timeouts, cancellation, stdin for commit messages).
  Partial staging computes the new index content from the line diff and writes it with
  `hash-object -w` + `update-index --cacheinfo`, so no patch text is involved.
- Build order: Changes view → diff tab → hunk/line staging → branches + sync → file history.

## 3. Engineering practices
- Strict Swift 6 concurrency, warnings as errors.
- Unit tests for every FienKit module; property/fuzz tests for the buffer and editor commands.
- Perf budgets enforced by benchmarks in CI (startup, open, keypress latency, scroll, search).
- Signposts (`os_signpost`) on all hot paths, so Instruments can see them.
- Small, focused PRs per milestone task.

## 4. Decisions still needed
- **License:** MIT / Apache-2.0 / GPL. *LICENSE currently holds an MIT placeholder; confirm or replace.*
- **GitHub repo:** create now (public or private until v1?).
