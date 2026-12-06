# App icon concepts

**Chosen: C (lines).** The shipping icon is `App/AppIcon.icon` (Icon Composer document: the lines are separate glass layers over a GitHub Dark gradient, so macOS 26 renders default, dark, clear and tinted variants). Preview a rendition with `ictool App/AppIcon.icon --export-image --output-file out.png --platform macOS --rendition ClearDark --width 512 --height 512 --scale 1` (ictool is inside Xcode’s Icon Composer.app).

Three minimalist directions on the macOS icon grid (824 pt body on a 1024 canvas), in the
bundled GitHub Dark palette (`#0d1117`–`#1c2330`) with one GitHub-blue accent (`#2f81f7`).

| File | Idea |
|---|---|
| `fien-icon-a-f-caret.svg` | A lowercase **f** whose stem is the text caret and whose crossbar is a selection. Most ownable; reads down to 16 px. |
| `fien-icon-b-caret.svg` | One glowing caret at the end of a quiet line of text. Purest, but faint below 32 px. |
| `fien-icon-c-lines.svg` | Indented lines of code that read as a horizon; one line selected, caret at its end. Strongest at small sizes. |

`preview-sheet.png` shows each at 384, 128, 64, 32 and 16 px on light and dark backgrounds.
Re-render with `rsvg-convert -w 1024 -h 1024 <file>.svg -o <file>.png`.
