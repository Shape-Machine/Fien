---
name: fien-release
description: Cut a Fien release. Bumps the version, refreshes the README screenshots, builds the release DMG, commits, tags, pushes and publishes a GitHub release. Use when asked to release, ship, tag or package Fien, make a DMG, or refresh the README screenshots.
---

# fien-release

Cuts a Fien release from the repository root. All text written here follows [docs/VOICE.md](../../../docs/VOICE.md): the release notes, commit message and README.

Ask the user with AskUserQuestion when a step below says to ask. Don't skip a check. Running this skill is the user's go-ahead to push to `origin` and publish the GitHub release in step 8, but stop and ask if anything there looks wrong (no `origin`, a tag that already exists on GitHub, `gh` not signed in).

## 1. Check the starting state

- Run `git status --short`. If anything is uncommitted, stop and ask whether to commit it first or release without it.
- Run `git fetch origin` and check `git status -sb`: the branch must be `main` and not behind `origin/main`.
- Run `gh auth status` and `gh repo view --json nameWithOwner,visibility`, and note whether the repository is public.
- Run `git tag --sort=-v:refname | head -1` for the last release tag (none yet means this is the first release).
- Read the current version from `project.yml`: `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`.

## 2. Choose the version

Ask which bump to make. Offer patch, minor and major, with the resulting numbers. Then edit `project.yml`:

- `MARKETING_VERSION`: the new version, e.g. `"0.2.0"`.
- `CURRENT_PROJECT_VERSION`: the previous value plus 1. It always increases, even for a patch release.

Update the `Latest release:` line in `README.md` to the new version.

## 3. Test

```sh
cd Packages/FienKit && perl -e 'alarm 590; exec @ARGV' swift test --scratch-path ../../build/spm-release; pkill -f 'spm-release.*swiftpm-testing-helper'
```

Every test must pass. If one fails, stop and report it with its output. If a scratch path gives odd failures, delete `build/spm-release` and rerun; stale build products have caused false failures before.

## 4. Refresh the screenshots

```sh
scripts/screenshots.sh
```

- The script builds Debug, opens the demo project in `scripts/screenshots/demo` with throwaway settings, and writes the PNGs to `docs/screenshots/`.
- It never brings Fien to the front, and it leaves the user's own settings and any running copy of Fien alone.
- The themes shot needs network access to Open VSX.

Read every PNG and check it before going on:

- the sidebar shows the Ledger project, with "Changes 1";
- the status bar has no "Indexing" text;
- the Markdown is rendered, with no stray characters;
- the diff shows two hunks;
- the palette lists the "Go to" commands;
- the theme grid has loaded.

If one is wrong, fix the cause and rerun the script. Don't hand-edit images.

If a UI change makes a screenshot misleading, or adds a feature worth showing, update the `shot` lines at the bottom of `scripts/screenshots.sh` and the image list in `README.md` together. Shots are driven by `FIEN_DEBUG_COMMANDS`, a `;`-separated list run one per second. It accepts any palette command ID from `Commands.swift`, plus `add_folder:<path>`, `open:<path>`, `git_diff:<repo-relative path>[:staged]`, `prefs_tab:<tab>` and `palette_query:<text>`.

## 5. Write release notes

From `git log <last tag>..HEAD --oneline`, or the full log for the first release, write `build/NOTES-<version>.md` (not under `build/release/`, which `release.sh` deletes):

- `# Fien <version>` as the title.
- One line per user-visible change, starting with a past-tense verb: `Added…`, `Changed…`, `Fixed…`.
- No internal refactors, test-only changes or commit hashes.

Show the notes to the user and apply their edits.

## 6. Commit and tag

```sh
git add -A
git commit -m "Release <version>"    # body: the release notes; end with the Co-Authored-By trailer
git tag -a v<version> -m "Fien <version>" -m "<release notes>"
```

## 7. Build the DMG

Build from the tagged commit, so the DMG matches the tag. The DMG link in the README's Install section points to the GitHub releases page, so it needs no edit per release.

- **Developer ID available** (`FIEN_TEAM_ID` and `FIEN_NOTARY_PROFILE` set, or the user gives them):
  ```sh
  FIEN_TEAM_ID=… FIEN_NOTARY_PROFILE=… scripts/release.sh
  ```
  This signs, notarizes, staples and runs the Gatekeeper checks. Notarization takes a few minutes, so run it in the background.
- **No Developer ID:** ask before building an ad-hoc DMG:
  ```sh
  FIEN_ADHOC=1 scripts/release.sh
  ```
  An ad-hoc DMG is for local testing only. Gatekeeper blocks it on other Macs until it's opened with right-click ▸ Open. Say so in the report.

The output is `build/release/Fien-<version>.dmg` and `.zip`, plus their SHA-256 sums.

## 8. Push and publish on GitHub

```sh
git push origin main
git push origin v<version>
gh release create v<version> build/release/Fien-<version>.dmg build/release/Fien-<version>.zip \
  --title "Fien <version>" --notes-file build/NOTES-<version>.md --verify-tag
```

- An **ad-hoc** DMG goes up with `--prerelease`. Add this line to the end of the notes: `Not notarized: open Fien with right-click ▸ Open the first time.`
- Append the SHA-256 sums to the notes before publishing, as a short `Checksums` section.
- Afterwards, run `gh release view v<version> --json url,assets` and confirm that both assets were uploaded.

## 9. Report

Tell the user:

- the version and tag;
- the GitHub release URL;
- the DMG and zip paths, with their SHA-256 sums;
- whether the DMG is notarized or ad-hoc;
- which screenshots changed;
- the release notes.
