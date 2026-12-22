---
paths:
  - "docs/**"
  - "AGENTS.md"
  - ".claude/**"
  - "scripts/check_*"
  - "scripts/design_baseline.json"
---

# Docs and design checks

What each check stops, and how its lists and exceptions work: "Repository checks" in `docs/architecture.md` and section 9 of `docs/design/ui.md`.

- Each message says what to change. Fix the document or the code; never loosen a check or widen its exceptions to get green.
- A change to code that a document describes changes that document too, and `docs/architecture.md` when it adds or removes a directory of Swift sources, a top-level folder or a `scripts/check_*` check, or moves a shared path.
- When a check truly does not apply, say so on a line of its own in the PR description or a commit message:

| Line | Says |
|---|---|
| `Docs-not-needed: <reason>` | the document that describes this code needs no change |
| `Tour-not-needed: <reason>` | a new surface needs no tour stop |
| `Mockups-not-affected: <reason>` | files a list covers changed, nothing approved did |
| `Approved-list-change: <link to the owner's answer>` | an approved row was dropped or rewritten |
| `Glossary-removed: <when the owner changed it>` | a term left the glossary in `docs/design/copy.md` |

- One line of code that needs an exception says why at its end or just above it: `// design-allow: <rule> <reason>`.
- `scripts/design_baseline.json` lists code older than a rule and only shrinks: `python3 scripts/check_design.py --update`.
- Write prose in `AGENTS.md`, `.claude/rules/` and `docs/` one sentence per line (a bullet's further sentences indented under it), because two edits to one long line always conflict.
- Finished or superseded plans, audits and acceptance records move to `docs/archive/`, with a first line saying they are history and not a reason to change code, and a row in `docs/archive/README.md`.
  Move, never delete, and never change the original text.
