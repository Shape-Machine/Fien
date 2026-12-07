# Fien voice and tone

Fien is a fast, Mac-native editor for seasoned developers. Its text should feel like the tool itself: quiet, precise, and out of the way.

These rules apply to every piece of text Fien shows or ships: UI labels, menus, the command palette, tooltips, alerts, status messages, Settings, the default `settings.json` docs, the README and other docs, release notes, commit messages and code comments.

## Principles

1. **Quiet and precise.** Calm, exact, no hype. Say what is true and stop.
2. **As short as clear allows.** Use the fewest words that remove ambiguity. Fragments are fine in labels.
3. **Impersonal.** The app never says "I", "we" or "Fien" as the speaker. Use "you" only when a sentence can't be written without it.
4. **Plain words unless they're ambiguous.** Write "language server", "line endings", "stage change". Keep a technical term (regex, UTF-8, hunk, BOM) only when the plain word loses precision.
5. **Name a feature by what it does.** "Go to file", "Go to symbol", "Command palette". No branded names such as "Goto Anything".

## Mechanics

- **Sentence case everywhere**: menus, buttons, tabs, palette commands, Settings labels, window titles. "Reveal in Finder", "Toggle word wrap", "Open recent".
  - Proper nouns and product names keep their case: Finder, Git, Markdown, Swift, UTF-8, macOS, and language server names as their projects write them (TypeScript Language Server, rust-analyzer).
  - Standard macOS menu items are sentence case too: "Hide others", "Bring all to front", "Select all".
- **No exclamation marks.** Ever.
- **Contractions are fine**: can't, don't, isn't, won't.
- **No "please", "sorry", "oops" or "unfortunately".** Don't apologize or plead.
- **Ellipsis (…)** only when a command needs more input before it acts, such as opening a dialog, picker or prompt: "Save as…", "Go to file…", "Go to line…", "Settings…". In-progress labels also take one: "Fetching…", "Searching…". Always use the single `…` character, never three dots.
- **Shortcuts** use Mac symbols in parentheses after the label: "Go to file… (⌘P)". Write chords with a space between them: "(⌘K ⌘B)".
- **Quote file names and other user values without quotation marks** where layout already sets them apart. In running text, write them as they are: `Can't save app.swift: the disk is full.`
- **Numbers** are digits: "3 changes", "1 file". Use the singular for exactly one.
- **No trailing period** on labels, buttons, menu items, tooltips that are fragments, or one-line status messages. Use full stops in multi-sentence text.

## Patterns

### Errors: what failed, then why

`Can't <verb> <thing>: <reason>.`

- `Can't save app.swift: the disk is full.`
- `Can't open big.log: permission denied.`
- `Can't start the language server for Python: pyright not found.`

Add a fix only when it isn't obvious from the reason. Never blame the user, and never just say "An error occurred".

### Confirmations: question, cost, verb buttons

- **Title:** the question, naming the thing. `Discard changes to app.swift?`
- **Body:** the cost, only if it isn't already obvious. `This can't be undone.`
- **Buttons:** verbs that repeat the action. `Discard` / `Cancel`. Never `Yes` / `No`. An alert that only informs, with nothing to decide, uses a single `OK`.
- Destructive buttons say exactly what they destroy: `Delete`, `Discard`, `Revert`, not `Continue`.

### Empty states: the fact, then the next action

- `No folder open. Open one (⌘O)`
- `No results`
- `No changes`

Show a shortcut only if it helps. No personality, illustrations or filler text.

### Success: always a brief status

Confirm every user action in the status bar with a past-tense fragment, with no period:

- `Saved`
- `Path copied`
- `Staged 3 changes`
- `Reverted app.swift`

### Settings

- **Label:** a noun phrase or short imperative in sentence case. `Word wrap`, `Show line numbers`.
- **Description:** one line saying what the setting changes. No defaults, no history, no "this option allows you to".
  - `Hide Markdown syntax except on the caret line.`
- **settings.json comments** follow the same rule: one line of effect, then the allowed values if they aren't obvious.

### Tooltips

A fragment naming the action, plus the shortcut: `Split editor (⌘\)`. No period.

## Word list

| Use | Don't use |
|---|---|
| Go to file… | Goto Anything, Quick open |
| Go to symbol… | Goto Symbol |
| Go to definition | Goto Definition |
| Command palette | Command Palette |
| Language server | LSP (in UI text) |
| Line endings | EOL |
| Hunk (a block in a diff: Stage hunk, Revert hunk) | Change, block |
| Git (commands, palette category, sidebar) | Source control, git |
| Sidebar | Side bar, side-bar |
| Set syntax… | Set language, Syntax mode |
| Light appearance, dark appearance | Light Mode, Dark Mode |
| Folder | Directory (in UI text) |
| Can't | Cannot, Unable to, Failed to |
| Settings | Preferences |
| Delete | Remove (when the file is gone from disk) |
| Close | Remove (when only the tab or folder leaves the window) |

## Non-UI text

- **Command-line output:** Unix style. Lowercase after the `fien:` prefix, no trailing period: `fien: can't open foo: no such file`.

- **README and docs:** the same voice. Lead with what the reader can do. No marketing adjectives (blazing, powerful, seamless, delightful).
- **Release notes:** one line per change, starting with a verb in past tense: `Fixed…`, `Added…`, `Changed…`.
- **Commit messages:** imperative summary of 72 characters or fewer, in sentence case and with no trailing period: `Add unified diff layout`. Bullets in the body say what changed and why.
- **Code comments:** say why, not what. Use full sentences only when they're needed. No jokes, no "TODO: fix later" without a reason.

## Checklist before shipping text

- [ ] Sentence case, no exclamation marks, no please/sorry.
- [ ] As short as possible without becoming ambiguous.
- [ ] Errors say what failed and why.
- [ ] Destructive buttons are verbs naming the action.
- [ ] Ellipsis only where more input follows, using the `…` character.
- [ ] Shortcuts in parentheses with Mac symbols.
- [ ] Terms match the word list.
