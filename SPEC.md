# Fien — Product Spec (v1)

A fast, Mac-native plain-text and code editor with no AI features. It should feel like Sublime Text, rebuilt natively for macOS 26 Tahoe. The goal: an editor its author is happy to use every day.

## Principles
- **Speed is the feature.** Instant startup and typing at any file size, up to multi-GB files.
- **Keyboard first,** Sublime-style. Every command works from the palette and can be rebound.
- **Native Mac.** Real Mac windows, menus and shortcuts, and Liquid Glass chrome.
- **Plain text only.** No rich text, no word processing, no AI.
- **Built for the author first,** source-available under the PolyForm Noncommercial License.

## Platform & Tech
| Area | Decision |
|---|---|
| OS | macOS 26 Tahoe and later |
| Language | Swift 6, all of it (no Rust or FFI) |
| App shell | SwiftUI for windows, sidebar, tabs, palette and settings |
| Editor view | Custom rendering on AppKit (NSView with Core Text, Metal if needed), not TextKit |
| Buffer | Rope (or piece tree) on memory-mapped files, so multi-GB files open and edit lazily |
| Syntax | Tree-sitter (highlighting, folding, symbols, indentation) |
| Plugins | None in v1. The internal command and extension points are kept clean so plugins can come later |

Because the editor uses its own renderer, Fien also owns: IME and marked text (`NSTextInputClient`), VoiceOver accessibility, bidi and emoji/grapheme handling, selection, drag and drop, and services.

## Features (v1 = "full feature set" before daily use)

### Editing
- Multi-cursor and multi-select: Cmd+D (next match), Cmd+Shift+L (split selection into lines), column selection, Option-drag.
- Code folding (Tree-sitter driven). **No minimap.**
- Auto-indent, bracket matching and auto-close, comment toggle, line move and duplicate.
- Unlimited undo and redo, grouped sensibly.
- Soft wrap set per file type (on for .txt, off for code and Markdown).
- Encodings and line endings detected and preserved.

### Navigation
- Command palette (Cmd+Shift+P): fuzzy search over every command.
- Goto Anything (Cmd+P): fuzzy file open, `@symbol`, `:line`.
- Go to symbol in the file and across the project.

### Projects & Layout
- Open a folder as a project, with a file tree sidebar, tabs, and session restore.
- Split panes (editor groups, each with its own tabs).
- Single-window-per-project focus. No distraction-free mode and no tab dragging between windows in v1.

### Search
- In-file find and replace: regex, case, whole word, incremental highlighting.
- Project-wide find and replace at ripgrep-class speed: respects .gitignore, parallel, streams results into a panel.

### Code Intelligence (no AI)
- **Full LSP client:** completions, go to definition and references, hover, diagnostics, rename, formatting, code actions, signature help.
- **LSP manager GUI:** finds servers already on PATH and Homebrew, and offers one-click installs from a curated registry into `~/Library/Application Support/Fien/servers`. Custom server paths are supported.
- First-class languages: **Swift** (sourcekit-lsp), **TypeScript/JavaScript** (+JSON/HTML/CSS), **Python** (basedpyright/pyright), **Go** (gopls), **Rust** (rust-analyzer).
- Other languages: Tree-sitter grammars for highlighting, plus LSP if the user installs a server.

### Git
- Gutter marks for added, changed and deleted lines; file status in the sidebar; current branch shown.
- No staging or committing inside Fien.

### Terminal
- Built-in terminal panel (e.g. SwiftTerm), opening at the project root.
- In a terminal, ⌘ shortcuts (chords included) go to Fien; Control and Option keys go to the shell, except ⌃Tab, ⌃⇧Tab and ⌃`. A binding whose `when` names `terminalFocus` claims its key.

### Notes / Markdown
- Markdown highlighting in the editor.
- Rendered Markdown preview pane, side by side.
- macOS spell check in prose files, comments and strings.

### Appearance
- Separate light and dark themes that follow the system.
- Import TextMate/Sublime `.tmTheme` and VS Code theme JSON.
- Liquid Glass on the sidebar, tab bar and palette. The editor surface stays solid.
- Font ligatures (JetBrains Mono, Fira Code, …).

### Settings & Keys
- Settings live in a JSON file (dotfile-friendly), with a native Settings window over it. Both stay in sync.
- Sublime-style default keybindings layered on standard Mac shortcuts. Every binding can be remapped in a keymap JSON.

### Safety
- **Hot exit:** quit anytime, and unsaved and untitled buffers come back exactly as they were. Saving to disk stays explicit.

### CLI
- `fien .`, `fien path/file:42:7`, and `fien --wait` (for use as `$EDITOR`).

## Out of scope for v1
AI features of any kind, rich text, minimap, plugins, a full git client, distraction-free mode, multi-window tab dragging. Distribution (GitHub releases, Sparkle, Homebrew, App Store) is deferred.

## Open Questions / Risks
1. **App Store vs. sandbox.** A sandboxed App Store build conflicts with LSP binary downloads, the built-in terminal, running external tools, and the CLI helper. Recommendation: a direct-download build is the main one; an App Store build, if any, ships later with reduced features.
2. **License:** not chosen yet (MIT, Apache-2.0 or GPL).
3. **Long path to daily use.** "Full feature set first" plus a custom renderer is a large build. It needs internal milestones (renderer → editing → projects/search → LSP → git/terminal/markdown → themes) even though daily use starts at the end.
4. **Custom renderer correctness:** IME (CJK), accessibility and huge-file editing need early prototypes and benchmarks.
