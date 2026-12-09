import Foundation

extension Settings {
    /// Documented default settings (JSONC).
    /// Parsing this text yields exactly `Settings()` (verified by tests).
    public static let defaultFileContents: String = #"""
    // Fien — default settings
    //
    // This file is read-only. Copy any setting into your own settings file to change it
    // (Fien ▸ Settings… ▸ Edit settings.json, or the command palette: Settings: Open
    // settings.json). Comments and trailing commas are allowed in settings files.
    //
    // Per-language overrides use the language id in brackets, e.g.
    //   "[markdown]": { "word_wrap": "on", "font_size": 15 },
    //   "[go, makefile]": { "insert_spaces": false },
    {
      // ── Font ─────────────────────────────────────────────────────────────
      // Font family name. "" uses the system monospaced font (SF Mono).
      "font_family": "",
      // Font size in points.
      "font_size": 13,
      // Line height as a multiple of the font size.
      "line_height": 1.45,
      // Render programming ligatures when the font provides them (Fira Code, JetBrains Mono, …).
      "font_ligatures": true,

      // ── Interface font ───────────────────────────────────────────────────
      // Font family for the sidebar, tabs, palette, status and find bar. "" uses the system font.
      "ui_font_family": "",
      // Interface font size in points. Other interface text scales with it.
      "ui_font_size": 13,

      // ── Indentation & wrapping ───────────────────────────────────────────
      // Width of a tab character, in columns.
      "tab_size": 4,
      // Insert spaces when pressing Tab.
      "insert_spaces": true,
      // Guess tab_size / insert_spaces from a file's contents when it is opened.
      "detect_indentation": true,
      // Wrap long lines at the window edge: "off" or "on".
      "word_wrap": "off",
      // Columns at which to draw vertical rulers, e.g. [80, 120].
      "rulers": [],

      // ── Display ──────────────────────────────────────────────────────────
      // Show line numbers in the gutter.
      "show_line_numbers": true,
      // Highlight the line containing the caret.
      "highlight_current_line": true,
      // Draw whitespace characters: "none", "selection" (only inside selections) or "all".
      "render_whitespace": "selection",
      // Draw indentation guides.
      "show_indent_guides": true,
      // Blink the caret.
      "cursor_blink": true,
      // Allow scrolling the last line to the top of the view.
      "scroll_past_end": true,

      // ── Editing ──────────────────────────────────────────────────────────
      // Insert the closing bracket or quote when typing an opening one.
      "auto_close_brackets": true,
      // Keep (and adjust) indentation when pressing Return.
      "auto_indent": true,
      // Remove trailing whitespace from every line when saving.
      "trim_trailing_whitespace_on_save": false,
      // Make sure files end with a newline when saving.
      "ensure_newline_at_eof": true,

      // ── Folding ──────────────────────────────────────────────────────────
      // What to fold when a file opens: "none", "imports" (the import block), "comments"
      // (the header comment and comments of 4+ lines), "level_1" / "level_2" / "level_3"
      // (regions at that depth), "all", or a list such as ["imports", "comments"].
      "fold_on_open": "none",

      // ── Layout ───────────────────────────────────────────────────────────
      // Where editor tabs go: "left" or "right" (a vertical list), "top" or "bottom".
      "tab_placement": "top",
      // Which side of the window the file sidebar is on: "left" or "right".
      "sidebar_position": "left",
      // Height of each file row in the sidebar, in points: 20 is compact, 24 regular, 30 roomy.
      "sidebar_row_height": 24,

      // ── Themes ───────────────────────────────────────────────────────────
      // Theme used when macOS is in Light mode.
      "theme_light": "GitHub Light Default",
      // Theme used when macOS is in Dark mode.
      "theme_dark": "GitHub Dark Default",

      // ── Session ──────────────────────────────────────────────────────────
      // Quit without prompting; unsaved and untitled buffers are restored on next launch.
      "hot_exit": true,
      // Reopen the previous windows, projects and tabs on launch.
      "restore_session": true,

      // ── Files & search ───────────────────────────────────────────────────
      // Names or glob patterns hidden from the sidebar and Go to file.
      "file_exclude_patterns": [".git", ".DS_Store", ".svn", ".hg"],
      // Names or glob patterns skipped by Find in files, in addition to file_exclude_patterns.
      "search_exclude_patterns": ["node_modules", ".build", "build", "dist", "DerivedData"],
      // Skip files ignored by .gitignore in the sidebar, Go to file and Find in files.
      "respect_gitignore": true,
      // Pick the language for files by pattern, when Fien guesses wrong. A pattern without "/"
      // matches the file name, one with "/" the end of the path; the value is a language id or
      // name. Example: { "*.html": "django-html", "emails/**/*.txt": "jinja" }.
      "file_associations": {},

      // ── Prose ────────────────────────────────────────────────────────────
      // Check spelling in prose files, comments and strings.
      "spell_check": true,
      // Render Markdown inline, showing markup only on lines with a caret or selection.
      "markdown_live_preview": true,

      // ── Terminal ─────────────────────────────────────────────────────────
      // Shell executable for the terminal panel. "" uses $SHELL.
      "terminal_shell": "",
      // Terminal font size in points. 0 uses the editor's font_size.
      "terminal_font_size": 0,
      // Terminal font family. "" uses the editor's font_family.
      "terminal_font_family": "",

      // ── Limits ───────────────────────────────────────────────────────────
      // Files larger than this (MB) open without syntax highlighting or soft wrap.
      "large_file_threshold_mb": 50,
      // Disable syntax highlighting for files larger than this (MB).
      "syntax_max_file_mb": 20,
      // Do not start language servers for files larger than this (MB).
      "lsp_max_file_mb": 10,

      // ── Language servers ─────────────────────────────────────────────────
      // Per-server overrides keyed by server name, e.g.
      //   "lsp": { "rust-analyzer": { "path": "/opt/homebrew/bin/rust-analyzer" },
      //            "pyright": { "enabled": false },
      //            "gopls": { "args": ["-remote=auto"] } }
      "lsp": {},

      // ── Misc ─────────────────────────────────────────────────────────────
      // Show Git added, modified and deleted marks in the gutter.
      "git_gutter": true,
      // How diff tabs show changes: "side_by_side" (old and new in two columns) or "unified"
      // (one column, removed lines above added ones).
      "diff_layout": "side_by_side",
      // Show completions automatically while typing.
      "completion_auto_trigger": true,
      // Offer words from open documents as completions.
      "word_completion": true,
    }

    """#

    /// Short template written when the user settings file does not exist yet.
    public static let userFileTemplate: String = #"""
    // Fien settings. See the default settings for every available key.
    // Comments and trailing commas are allowed.
    {
      // "font_size": 14,
      // "theme_dark": "GitHub Dark Default",
      // "[markdown]": { "word_wrap": "on" },
    }

    """#
}
