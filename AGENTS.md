# AGENTS.md

Guidance for AI agents and contributors working on Fien.

## Voice and tone

All user-facing text, and the text of docs, commit messages and code comments, must follow [docs/VOICE.md](docs/VOICE.md). Read it before you add or change any string. In short:

- quiet and precise;
- as short as clear allows;
- impersonal, with no "I" or "we";
- sentence case everywhere;
- no exclamation marks, "please" or "sorry";
- errors say what failed and why.

## Project docs

- [SPEC.md](SPEC.md): product spec and principles.
- [PLAN.md](PLAN.md): implementation plan.
- [LICENSE](LICENSE): PolyForm Noncommercial 1.0.0. Contributions need the CLA in [docs/CLA.md](docs/CLA.md); see [CONTRIBUTING.md](CONTRIBUTING.md).

## Releasing

Use the `fien-release` skill ([.claude/skills/fien-release/SKILL.md](.claude/skills/fien-release/SKILL.md)). It bumps the version, runs the tests, refreshes the README screenshots (`scripts/screenshots.sh`), writes release notes, commits, tags, and builds the DMG (`scripts/release.sh`). After any UI change that a screenshot shows, rerun `scripts/screenshots.sh`.
