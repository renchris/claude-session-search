---
status: open
---

# Improvement ledger — claude-session-search

The dedup ledger for `/exhaust-improvements` (adapter: `.claude/commands/exhaust-improvements.md`).
A row here is adjudicated: a later pass does not raise it again without new evidence. Build
readiness: n/a — an owned local tool, no customer platform.

## Pass log

| Date | Scanned sha | Lenses run | Security enumeration | NOT covered |
|---|---|---|---|---|
| 2026-12-10 | `513a9b9` (trunk `2a3774b` + adapter) | A, C, D, F, G, H, K (B, E, I, J n/a: no React or Next) | G cloudflare: full, **partial** (35 units, 6 candidate, nothing executed). H codex-security: full, **partial** (sealed `513a9b9_20261210T135621Z`; 4 deferrals on runtime facts). K Astra: **4 of 5 shards safeguard_flag** (gap), `scripts/lib/` shard clean. D: full read of shipped source. | Real transcripts, index and installed copies (out of bounds); claude-infrastructure's copy of the hooks; full bats suite (stopped at 44/386 under host load; CI covers it); tests and golden files read by grep only. 5 open security findings held privately. |

Next pass: G, H and K have no complete enumeration (P1), so each runs full again; by P2 nothing
here suppresses a security unit. A, C, D and F re-run whole and dedup against the rows below.

## Landed

| Date | Commit | Item |
|---|---|---|
| 2026-12-10 | `908fc20` | README privacy note overstated picker API calls |
| 2026-12-16 | `3847969`, `c6a9666` | Queue 1: sources rank by an explicit priority, and a recorded cwd beats a path decoded from a projects directory name; the row's source moves with its path kind |
| 2026-12-16 | `13e0356`, `c5430e3` | Queue 3: the SessionEnd first-prompt fallback reads `user` lines, and never blanks a prompt sessions-index supplied |
| 2026-12-16 | `dab3d95` | Queue 5: the uncalled `session_index_stats` and `session_index_rebuild_chunks_fts` are gone |
| 2026-12-16 | `7fd035c`, `746d61f`, `d280f0b` | Queue 6: SessionEnd chunks its own session in the background (session id checked, `python3 -E -s`) |
| 2026-12-16 | `b0b6f85` | Queue 13: a hook's row and its FTS entry are written in one transaction |
| 2026-12-16 | `5ec2cc7` | Review follow-up: a transcript cwd containing a newline is kept whole |
| 2026-12-16 | `a3d9fa5` | Review follow-up: a recorded path that wins from a lower-ranked source takes its source along, so the next sweep keeps it |
| 2026-12-16 | `e3d5ffb` | Review follow-up: a transcript path starting with a dash is read as a file by `dirname`, `head` and the chunker |
| 2026-12-16 | `ff143eb`, `821caf1`, `3bbd949`, `d8cda81`, `09b32f9` | The 5 privately held security findings of the 2026-12-10 pass: helpers hand fields one per line and `message_count` reaches SQL only as digits; the transcript path reaches python as an argument; inline interpreters keep the working directory off `sys.path`; the index, its WAL/SHM and the log are created and kept at 0600 (a symlinked file's target is left alone). The `/tmp` launchd stderr part stays with plan C18 |
| 2026-12-16 | `6421818` | Queue 2: any token that is not a pure FTS5 bareword is quoted (a `"` inside doubled), so `settings.json` and the `fly.io` synonym match instead of erroring |
| 2026-12-16 | `62b1597` | Queue 4: backfill Phase 4 and 5 writes go through the busy-retry wrapper with a timeout, so a locked DB exits 5 |
| 2026-12-16 | `494dff1` | Queue 7: the no-op bytecode pre-compile step is gone |
| 2026-12-16 | `12b0f67` | Queue 8: install refuses a `python3` older than 3.10 (asked of python itself) before writing anything |
| 2026-12-16 | `7596a75` | Queue 9: uninstall edits `settings.json` first and keeps the hook files when that edit fails |
| 2026-12-16 | `b7b907c` | Queue 10: the plist contract test runs each plist's own `ProgramArguments` and parse-checks both plists |
| 2026-12-16 | `00f9c57` | Queue 11: preview also reads `<sid>/transcript.jsonl` (flat file first), and a session id that is not a plain id reads nothing |

## Queued

`docs/plans/EXHAUST_IMPROVEMENTS_2026-12-10.md` § Queue items 1-11 and 13 are landed. Open:

- Item 12 (the sweep holds the index lock for its whole scan): needs the no-change tick time on a real
  transcript count, which no lens may measure (real `~/.claude` is out of bounds), and the lock
  primitive itself waits on plan C10.
- Item 14 (the plists set no `PATH`): the plist content is owned jointly with claude-infrastructure
  (plan C18, operator decision); a `PATH` key has to land in both repos at once.

## Rejected, by design or duplicate

| Date | Lens | Where | Verdict | Why |
|---|---|---|---|---|
| 2026-12-10 | F | `hooks/lib/session-index-helpers.sh:432-448` `created_at` first-writer-wins | low value | the first writer is usually the start hook's true UTC time; the mislabelled local-time `Z` is plan B16.4 |
| 2026-12-10 | F | helpers `:155-193` vs `scripts/session-index-tag.py:1327-1334` lock split | duplicate | plan C10 (operator decision) |
| 2026-12-10 | F | helpers `:827-833` PRAGMA probe before ALTER | low value | not destructive; a failed tick retries |
| 2026-12-10 | F | `scripts/session-index-tag.sh` never installed | by design | a convenience wrapper; `install.sh` links the Python entry point |
| 2026-12-10 | F | `.python-deps` never created | low value | optional path for vendored deps |
| 2026-12-10 | F | `search_log.selected_id`/`selected_rank` never written | low value | reserved columns |
| 2026-12-10 | F | sweep tracking columns written, never read | low value | bookkeeping |
| 2026-12-10 | F | install/uninstall match hook commands by substring | duplicate | plan item for `css_settings_patch` |
| 2026-12-10 | F | uninstall leaves lock files and `/tmp` error logs | low value | inert files |
| 2026-12-10 | F, G | `bin/session-search.py:1672-1676` context LIKE wildcards | duplicate | plan B5.3 (framed and sanitized context) |
| 2026-12-10 | A, G, H | sweep plist keeps `ProcessType Background` beside `taskpolicy`; `/tmp` stderr paths | duplicate | plan C18 (plist ownership, operator decision) |
| 2026-12-10 | A | backfill plist uses `readlink -f` | by design | macOS 12.3+ floor; the script itself keeps the portable loop |
| 2026-12-10 | A | `tests/contract_modes.bats:83` documents an unimplemented NOTHING sentinel | low value | comment drift in a test helper |
| 2026-12-10 | G | fzf Ctrl-O `open` on a stored project path | low value | the path comes from Claude Code's own cwd record |
| 2026-12-10 | G | backfill arithmetic over jq timestamps | low value | jq emits numbers there |
| 2026-12-10 | G | `.github/workflows/demo.yml` installs an unpinned tool with `contents: write` | low value | manual-dispatch demo job on the owner's repo |
| 2026-12-10 | G | index rows not pruned when a transcript is deleted | low value | retention choice, not a leak beyond the index's own mode |
| 2026-12-10 | G | session IDs printed without display sanitizing | low value | IDs are validated UUIDs |
| 2026-12-10 | G | `install.sh:314` `chmod +x` follows existing links | duplicate | covered with the installer's link handling |
| 2026-12-10 | H | `assets/demo/build_demo_db.py` drops tables and removes the sibling `projects/` of the DB path it is given | low value | every caller passes a scratch `HOME`; never point it at a real index |
