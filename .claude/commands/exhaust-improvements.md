---
description: Exhaustive multi-lens improvement and security pass over claude-session-search (by-hand plan reconcile, the repo's own test gates, first-principles security review, grok-wiki, Cloudflare security-audit, Codex Security, GPT-6-Astra), adversarially verified into one ranked backlog. Thin adapter over the canonical command in reso-management-app.
argument-hint: "[all|gather-only|consolidate|<lens-name>] [--implement-safe|--plan-only]"
allowed-tools: ["Bash", "Glob", "Grep", "Read", "Edit", "Task", "Skill", "Workflow"]
---

# /exhaust-improvements — claude-session-search adapter

**The method is not here.** Read it from trunk, including its § "Running in a sibling reso repo":

```bash
git -C ~/Development/reso-management-app fetch -q origin main
git -C ~/Development/reso-management-app show origin/main:.claude/commands/exhaust-improvements.md
```

## What differs here

- **Stack:** a local CLI that full-text indexes Claude Code session transcripts: Bash hooks and
  maintenance scripts (Bash 3.2 compatible), a Python 3.10+ query engine over SQLite FTS5
  (`bin/session-search.py`), an fzf wrapper (`bin/claude-search`), launchd plists, and an
  installer that edits `~/.claude/settings.json`. No web server, no React, no Next: lenses B, E,
  I and J do not apply.
- **Dedup ledger:** `docs/plans/IMPROVEMENT_LEDGER.md` (created by the first pass, 2026-12-10).
  Also dedup against `docs/plans/cli-conventions.md`, the plan of record for CLI behaviour; its
  own open and out-of-scope items are not new findings.
- **Lens C (gates)** is CI's job list, run under a scratch `HOME` bootstrapped the way
  `.github/workflows/ci.yml` does it (copy `bin/` and `hooks/` into `$HOME/.claude/`, then
  `python3 assets/demo/build_demo_db.py "$HOME/.claude/session-index.db"`):
  `python3 -m unittest discover -s tests -p 'test_*.py'`, `bats tests/`,
  `bash tests/smoke-test.sh`, `bash tests/workflow-index-test.sh` (macOS only). `ruff check .`
  and `shellcheck` are advisory: CI does not run them.
- **Lens F** applies: the hooks, backfill, chunk and tag scripts and the engine share one SQLite
  schema across languages, which is the seam single-file review misses.
- **Security surface:** transcript text and file names flowing into SQL, FTS queries, shell
  commands and fzf `execute()` bindings; the installer's and uninstaller's edits to
  `settings.json`; file modes of the index, logs and lock files; the optional LLM query
  expansion that calls the Anthropic API.

## DO-NOT-FIX landmines

- **No lens may read real session transcripts (`~/.claude/projects/`), the real index
  (`~/.claude/session-index.db`) or real logs, and no lens may run the CLI, a hook or the
  installer against the real `HOME`.** Review the code; run tests only under a scratch `HOME`.
- **The hooks' stdin JSON contract belongs to Claude Code.** A finding that asks to change what
  a hook receives is out of scope; change only how the hook handles it.
- **`hooks/session-index-sweep.sh` uses BSD `stat -f` with no GNU fallback by design** (macOS
  only; `ci.yml` runs its test only on macOS). Do not report the missing GNU branch.
- **Do not `ruff format` `bin/session-search.py`, `scripts/session-index-tag.py` or
  `scripts/session-index-chunk.py`** (`ruff.toml` excludes them so diffs stay reviewable).

## Landing

No `CLAUDE.md` and no deploy. CI runs on push to `main`. Land documents and mechanical fixes the
gates above cover by fast-forwarding `main` after the gates pass locally; park anything
behavioural on a branch with a plan under `docs/plans/`.
