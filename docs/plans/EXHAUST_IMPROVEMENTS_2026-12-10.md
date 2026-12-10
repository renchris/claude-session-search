---
status: open
---

# Exhaust-improvements report — 2026-12-10 @ `513a9b9`

## Phase 0 (Agent Team Orchestration) for the queue below

- **Execution locus:** S, one dispatched session per wave. Wave 1 is the privately held security
  fixes (one branch, one commit each). Wave 2 is queue items 1-10, file-disjoint by owner:
  engine (`bin/session-search.py`: 2, 11), hooks (`hooks/`: 1, 3, 5, 12, 13), maintenance scripts
  (`scripts/`: 4, 6), installer (`install.sh`, `uninstall.sh`: 7, 8, 9), tests (10). Each item under
  300 LOC; each lands with a test written first under the suite's scratch `HOME`.
- **Lead context budget:** this report is the whole brief; a wave lead recycles at 67%.

First pass in this repository (trunk `2a3774b` plus the adapter commit). Method: the canonical
`/exhaust-improvements` command in reso-management-app, through this repo's adapter
(`.claude/commands/exhaust-improvements.md`). Every lens ran a full first enumeration; there was no
prior pass to diff against.

**Open security findings: 5, held privately** (not named here because this repository is public and
they are not fixed). The fix plan for them lives with the private record.

## Pass kind per lens

| Lens | Prior pass | Decision |
|---|---|---|
| A by-hand reconcile | none | full: `docs/plans/cli-conventions.md` against HEAD, plus every file changed since that plan's last commit |
| B, E, I, J | n/a | not applicable: no React or Next (`README.md` stack; no `package.json`) |
| C repo gates | none | full: CI's job list under a scratch `HOME` |
| D first-principles security | none | full (P1) |
| F grok-wiki cross-file | none | full; every claim then refuted by an Opus verifier |
| G Cloudflare security-audit | none | full (P1), whole repo |
| H Codex Security | none | full (P1), whole repo |
| K GPT-6-Astra | none | full (P1), 5 shards |

Model note: the hunt (G) and review (A) slots ran on Opus at xhigh instead of Fable, under the
sweep's quota rule (Fable headroom was gone). Every finding went through an Opus refuter.

## Cross-lens convergence

Three security clusters were reached by three or more lenses each (D, G, H, and F for two of
them). They are among the 5 open findings above.

## Landed

| Commit | What |
|---|---|
| `513a9b9` | this adapter, and `.gitignore` tracks only `.claude/commands/` |
| `908fc20` | README privacy note: only the picker's initial query can reach the API; the as-you-type refresh passes `--no-llm` (`bin/claude-search:350`), as README's own ranking section already said |

## Queue (behavioural; each needs a test first)

Real, verified from code:

1. **Project paths decode lossily and the wrong source wins.** Every dash in an encoded project
   directory becomes a slash (`hooks/session-index-sweep.sh:39`, `scripts/session-index-backfill.sh:716`, `:842`,
   `hooks/session-index-end.sh:50`), and `ON CONFLICT` ranks sources by string order
   (`hooks/lib/session-index-helpers.sh:433-447`), so a sweep row overwrites the start hook's real
   cwd and a backfill `transcript` row outranks SessionEnd's `sessions-index`. Contradicts README's
   "wins on conflict". Fix: rank sources by an explicit priority, and prefer a recorded cwd over a
   decoded one.
2. **A query containing a dot returns nothing.** The tokenizer keeps `.` (`bin/session-search.py:1142`)
   but only tokens with spaces are quoted (`:979-991`), so `settings.json` is an FTS5 syntax error,
   swallowed at `:1381-1383`. The shipped synonym `fly.io` breaks the OR and prefix strategies for
   every `deploy` query. Fix: quote any token that is not a pure FTS5 bareword.
3. **The SessionEnd first-prompt fallback is dead**: it selects `type == "human"`
   (`hooks/session-index-end.sh:66-68`); every other reader uses `user`.
4. **Backfill Phases 4 and 5 bypass the retry wrapper**, so a locked DB there exits 1, not the
   documented 5 (`scripts/session-index-backfill.sh:782`, `:812`, `:958`).
5. **Unwired helpers**: `session_index_rebuild_chunks_fts` and `session_index_stats`
   (`hooks/lib/session-index-helpers.sh:754-787`) have no caller.
6. **Single-session chunk mode is never called** (`scripts/session-index-chunk.py:5`), so
   `--deep-search` covers sessions only as of the last backfill.
7. **The installer's bytecode pre-compile has no effect** for a script run directly
   (`install.sh:321-322`).
8. **The Python floor is not checked.** README requires 3.10; `install.sh:239-241` checks only that
   `python3` exists, and the stock macOS 3.9 crashes at import while the installer reports success.
9. **Uninstall removes hook files before it edits `settings.json`** (`uninstall.sh:313-323` then
   `:330-368`); a failed edit leaves hooks registered against missing files.
10. **The plist contract test is stale** (`tests/scripts_contract.bats:155`): it still runs the
    pre-`2a3774b` pipeline, no test runs the plists' real line-11 commands, and the sweep plist is
    never parse-checked.

Need one runtime fact before acting:

11. Preview looks only for the flat transcript layout (`bin/session-search.py:2555-2579`) while the
    sweep also indexes `<sid>/transcript.jsonl`. Depends on whether Claude Code writes the nested
    layout without a flat file beside it.
12. The sweep holds the index lock for its whole scan (`hooks/session-index-sweep.sh:26-63`) and
    SessionEnd gives up on a held lock (`hooks/session-index-end.sh:31-34`). Depends on how long a
    no-change tick takes on a real transcript count.
13. The row upsert and its FTS delete-then-insert are separate statements
    (`hooks/lib/session-index-helpers.sh:454-467`). Depends on how often a busy error lands between them.
14. The plists set no `PATH`; backfill needs `jq`. Depends on the macOS version's `/usr/bin`.

Plan status: `docs/plans/cli-conventions.md` is partly landed (Waves A and B landed; the width
follow-up and most of Wave C open; C10 and C18 wait on operator decisions).

## By-design, duplicate or low value (do not re-raise)

Recorded row by row in `docs/plans/IMPROVEMENT_LEDGER.md`.

## Per-lens coverage and what was NOT covered

- **A**: the plan and the 38 files changed since its last commit; Wave B rows checked by ~20
  landmarks, not row by row; unchanged code files read only where a lead needed them.
- **C**: `python3 -m unittest` 354 tests OK; `tests/docs.bats` 11/11 after the README change. The
  full `bats tests/` run (386 tests) was stopped at 44/44 ok because the host's load average was
  about 300; the smoke and workflow-index tests were not run this pass. CI runs all of them on push.
- **D**: every shipped source file read, `bin/session-search.py` in part plus a sink grep.
- **F**: 27 claims, each refuted or kept by an Opus verifier: 10 real, 5 need a runtime fact, the
  rest low value, duplicate or by design. Its own scratch `HOME` (`/tmp/css-review.QPHkWQ`) remains;
  removing it was refused, so it is left in place.
- **G**: 35 coverage units (28 covered, 6 candidate, 1 not applicable); tests and golden files by
  grep only; nothing executed (no OS sandbox).
- **H**: sealed scan `513a9b9_20261210T135621Z`, **partial**: 89 files inventoried, 30 read in full,
  tests by targeted search; 4 deferrals each wait on a runtime fact about Claude Code or launchd.
- **K**: 4 of 5 shards stopped by OpenAI's cyber safeguard (a coverage gap, not a clean result);
  the `scripts/lib/` shard ran and returned no findings.
- Not covered by any lens: real transcripts, the real index and the installed copies under
  `~/.claude` (out of bounds); claude-infrastructure's copy of the hooks, which the live machine runs.
