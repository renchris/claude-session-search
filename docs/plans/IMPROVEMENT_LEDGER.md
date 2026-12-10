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

## Queued

`docs/plans/EXHAUST_IMPROVEMENTS_2026-12-10.md` § Queue, items 1-14.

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
