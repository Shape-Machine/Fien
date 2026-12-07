# Fien

A fast, native code editor for macOS. Plain text and code, no AI.

![Fien editing a Swift file](docs/screenshots/editor.png)

## Features

- **Fast at any size.** Instant startup and typing, including multi-GB files.
- **Keyboard first.** Every command is in the command palette (⌘⇧P), and every shortcut can be changed.
- **Jump anywhere.** Go to file (⌘P), symbol (⌘R), line (⌃G) or definition (F12).
- **Multiple cursors**, column selection, folding, split panes.
- **Language servers** for completion, diagnostics, rename and formatting. Swift, TypeScript, Python, Go and Rust are preconfigured; missing servers install from Settings.
- **Git built in.** Gutter marks, a Changes list, side-by-side or unified diffs, and staging by file, hunk or line.
- **Markdown that renders as you type.** The syntax shows only on the line you're editing.
- **Themes** from Open VSX, or import VS Code, TextMate and Sublime themes.
- **Hot exit.** Quit at any time; unsaved files come back as they were.
- **Settings in JSON**, with a native Settings window over the same file.

![Markdown live preview](docs/screenshots/markdown.png)

![Side-by-side diff with hunk staging](docs/screenshots/diff.png)

![Command palette](docs/screenshots/palette.png)

![Theme browser](docs/screenshots/themes.png)

## Install

Requires macOS 26 or later.

Download `Fien-<version>.dmg` from [Releases](https://github.com/Shape-Machine/Fien/releases), open it, and drag Fien to Applications.

Latest release: 0.1.0

### Command-line tool

Run **Install fien command-line tool** from the command palette, then:

```sh
fien .                  # open the current folder
fien src/main.swift:42  # open a file at a line
git config --global core.editor "fien --wait"
```

## Build from source

Requires Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
scripts/build.sh            # Debug build
scripts/build.sh Release    # Release build
scripts/test.sh             # tests
```

The app is written in Swift 6. Most of the code lives in the `FienKit` package under `Packages/FienKit`.

## Settings

Settings live in `~/Library/Application Support/Fien/settings.json`. Open the file from Settings (⌘,) with **Edit settings.json**. Every option is documented in the default settings.

## License

Free for personal and other noncommercial use under the [PolyForm Noncommercial License 1.0.0](LICENSE). Commercial use, including use at work for a business, needs a separate license: ask at [fien@shapemachine.xyz](mailto:fien@shapemachine.xyz).

Contributions are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md).
