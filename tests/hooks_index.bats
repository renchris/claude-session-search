#!/usr/bin/env bats
# The indexing hooks and the row upsert they share, run against a fresh index in a scratch HOME.

load helpers

SID=11111111-2222-3333-4444-555555555555

setup() {
    sandbox_setup
    rm -f "$HOME/.claude/session-index.db"
    helpers session_index_init_db
}
teardown() { sandbox_teardown; }

# Runs one helper function (or any command) with the sandbox's helpers sourced.
helpers() {
    bash -c 'source "$HOME/.claude/hooks/lib/session-index-helpers.sh" && "$@"' _ "$@"
}

q() { sqlite3 "$HOME/.claude/session-index.db" "$1"; }

# upsert <sid> <path> <summary> <first_prompt> <source>: one row the way the hooks write it.
upsert() {
    helpers session_index_upsert_with_fts "$1" "$2" "$(basename "$2")" "$3" "$4" "" \
        2026-01-01T00:00:00Z 2026-01-01T00:00:00Z 1 "" "" "$5" "" "" "" "" ""
}

# transcript <path> <first user text>
transcript() {
    mkdir -p "$(dirname "$1")"
    jq -nc --arg t "$2" '{type: "user", message: {role: "user", content: $t}, cwd: "/x/my-repo"}' >"$1"
    jq -nc '{type: "assistant", message: {role: "assistant", content: [{type: "text", text: "ok"}]}}' >>"$1"
}

@test "a sweep never replaces the cwd the start hook recorded with a decoded directory name" {
    # The sweep is macOS-only (BSD stat -f, no GNU branch by design); CI runs it on macOS.
    [ "$(uname)" = Darwin ] || skip "the sweep is macOS-only"
    upsert "$SID" /x/my-repo "" "" session-start
    transcript "$HOME/.claude/projects/-x-my-repo/$SID.jsonl" "fix the parser"
    run bash "$HOME/.claude/hooks/session-index-sweep.sh"
    [ "$status" -eq 0 ]
    [ "$(q "SELECT project_path || '|' || project_name FROM sessions WHERE session_id = '$SID';")" = "/x/my-repo|my-repo" ]
    # The sweep still fills the content the stub lacked.
    [ "$(q "SELECT first_prompt FROM sessions WHERE session_id = '$SID';")" = "fix the parser" ]
}

@test "a decoded path still fills a row that has nothing better" {
    upsert "$SID" /x/my/repo "" "from sweep" session-sweep
    [ "$(q "SELECT project_path FROM sessions WHERE session_id = '$SID';")" = "/x/my/repo" ]
    upsert "$SID" /x/my-repo "" "" session-start
    [ "$(q "SELECT project_path FROM sessions WHERE session_id = '$SID';")" = "/x/my-repo" ]
}

@test "SessionEnd outranks a backfill transcript row, and lower sources never overwrite it" {
    # Backfill's transcript-only insert, with its decoded path.
    q "INSERT INTO sessions (session_id, project_path, project_name, summary, first_prompt, source, created_at, modified_at, message_count, indexed_at)
       VALUES ('$SID', '/x/my/repo', 'repo', '', 'from transcript', 'transcript', '2026-01-01', '2026-01-01', 1, '2026-01-01');"
    upsert "$SID" /x/my-repo "End summary" "End prompt" sessions-index
    [ "$(q "SELECT project_path || '|' || summary || '|' || first_prompt FROM sessions WHERE session_id = '$SID';")" = "/x/my-repo|End summary|End prompt" ]

    upsert "$SID" /x/my-repo "" "history prompt" history
    upsert "$SID" /x/my-repo "Legacy summary" "legacy prompt" history-legacy
    upsert "$SID" /x/my/repo "Sweep summary" "sweep prompt" session-sweep
    [ "$(q "SELECT project_path || '|' || summary || '|' || first_prompt || '|' || source FROM sessions WHERE session_id = '$SID';")" = "/x/my-repo|End summary|End prompt|sessions-index" ]
}

@test "history outranks a legacy history row" {
    upsert "$SID" /x/my-repo "" "history prompt" history
    upsert "$SID" /x/my-repo "" "legacy prompt" history-legacy
    [ "$(q "SELECT first_prompt || '|' || source FROM sessions WHERE session_id = '$SID';")" = "history prompt|history" ]
}

@test "a sweep keeps refreshing content on a row the start hook created" {
    upsert "$SID" /x/my-repo "" "" session-start
    upsert "$SID" /x/my/repo "" "first" session-sweep
    upsert "$SID" /x/my/repo "" "second" session-sweep
    [ "$(q "SELECT first_prompt || '|' || project_path FROM sessions WHERE session_id = '$SID';")" = "second|/x/my-repo" ]
}

@test "SessionEnd without a cwd keeps the recorded path" {
    upsert "$SID" /x/my-repo "" "" session-start
    t="$HOME/.claude/projects/-x-my-repo/$SID.jsonl"
    transcript "$t" "fix the parser"
    # A transcript with no cwd field, so only the directory name is left to decode.
    jq -c 'del(.cwd)' "$t" >"$t.tmp" && mv "$t.tmp" "$t"
    run bash "$HOME/.claude/hooks/session-index-end.sh" <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"$t\"}"
    [ "$status" -eq 0 ]
    [ "$(q "SELECT project_path FROM sessions WHERE session_id = '$SID';")" = "/x/my-repo" ]
}

@test "SessionEnd without a cwd takes the cwd the transcript recorded" {
    t="$HOME/.claude/projects/-x-my-repo/$SID.jsonl"
    transcript "$t" "fix the parser"
    run bash "$HOME/.claude/hooks/session-index-end.sh" <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"$t\"}"
    [ "$status" -eq 0 ]
    [ "$(q "SELECT project_path FROM sessions WHERE session_id = '$SID';")" = "/x/my-repo" ]
}

@test "SessionEnd takes first_prompt from the first user line when sessions-index has no entry" {
    t="$HOME/.claude/projects/-x-my-repo/$SID.jsonl"
    mkdir -p "$(dirname "$t")"
    jq -nc '{type: "user", message: {role: "user", content: [{type: "text", text: "array prompt"}, {type: "text", text: "two"}]}}' >"$t"
    run bash "$HOME/.claude/hooks/session-index-end.sh" <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"$t\",\"cwd\":\"/x/my-repo\"}"
    [ "$status" -eq 0 ]
    [ "$(q "SELECT first_prompt FROM sessions WHERE session_id = '$SID';")" = "array prompt two" ]

    S2=22222222-2222-3333-4444-555555555555
    t2="$HOME/.claude/projects/-x-my-repo/$S2.jsonl"
    transcript "$t2" "string prompt"
    run bash "$HOME/.claude/hooks/session-index-end.sh" <<<"{\"session_id\":\"$S2\",\"transcript_path\":\"$t2\",\"cwd\":\"/x/my-repo\"}"
    [ "$status" -eq 0 ]
    [ "$(q "SELECT first_prompt FROM sessions WHERE session_id = '$S2';")" = "string prompt" ]
}

@test "SessionEnd chunks its session once in the background and does not wait for it" {
    cat >"$HOME/.claude/bin/session-index-chunk.py" <<'PY'
import os, sys, time
home = os.environ["HOME"]
with open(os.path.join(home, "calls", "chunk"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
time.sleep(8)
open(os.path.join(home, "calls", "chunk.done"), "w").close()
PY
    t="$HOME/.claude/projects/-x-my-repo/$SID.jsonl"
    transcript "$t" "fix the parser"
    # 3>&- so the detached child cannot hold bats' output pipe open.
    run bash "$HOME/.claude/hooks/session-index-end.sh" 3>&- <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"$t\",\"cwd\":\"/x/my-repo\"}"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/calls/chunk.done" ]
    for _ in $(seq 1 100); do
        [ -s "$HOME/calls/chunk" ] && break
        sleep 0.1
    done
    [ "$(cat "$HOME/calls/chunk")" = "$SID --transcript=$t" ]
}

@test "SessionEnd without an installed chunk script starts nothing" {
    t="$HOME/.claude/projects/-x-my-repo/$SID.jsonl"
    transcript "$t" "fix the parser"
    run bash "$HOME/.claude/hooks/session-index-end.sh" <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"$t\",\"cwd\":\"/x/my-repo\"}"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/calls/chunk" ]
}

@test "upsert_with_fts leaves the row and its FTS entry in agreement" {
    upsert "$SID" /x/my-repo "first summary" "p" sessions-index
    upsert "$SID" /x/my-repo "second summary" "p" sessions-index
    [ "$(q "SELECT summary FROM sessions_fts WHERE session_id = '$SID';")" = "second summary" ]
    [ "$(q "SELECT COUNT(*) FROM sessions_fts WHERE session_id = '$SID';")" = 1 ]
}

@test "a failed FTS write leaves the sessions row unchanged too" {
    upsert "$SID" /x/my-repo "first summary" "p" sessions-index
    q "DROP TABLE sessions_fts;"
    run upsert "$SID" /x/my-repo "second summary" "p" sessions-index
    [ "$status" -ne 0 ]
    [ "$(q "SELECT summary FROM sessions WHERE session_id = '$SID';")" = "first summary" ]
}

@test "a richer source with no path of its own still takes the row's source, so a sweep cannot undo its prompt" {
    upsert "$SID" /work/my-repo "" "" session-start
    upsert "$SID" "" "" "End prompt" sessions-index
    upsert "$SID" /work/my/repo "" "sweep prompt" session-sweep
    [ "$(q "SELECT first_prompt || '|' || project_path || '|' || source FROM sessions WHERE session_id = '$SID';")" = "End prompt|/work/my-repo|sessions-index" ]
}

@test "SessionEnd never hands the chunker a session id it would read as an option" {
    cat >"$HOME/.claude/bin/session-index-chunk.py" <<'PY'
import os, sys
with open(os.path.join(os.environ["HOME"], "calls", "chunk"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
PY
    t="$HOME/.claude/projects/-x-my-repo/--backfill.jsonl"
    transcript "$t" "fix the parser"
    run bash "$HOME/.claude/hooks/session-index-end.sh" 3>&- <<<"{\"session_id\":\"--backfill\",\"transcript_path\":\"$t\",\"cwd\":\"/x/my-repo\"}"
    [ "$status" -eq 0 ]
    sleep 2
    [ ! -e "$HOME/calls/chunk" ]
}

@test "SessionEnd runs the chunker with PYTHONPATH and user site-packages ignored" {
    cat >"$HOME/.claude/bin/session-index-chunk.py" <<'PY'
import os, sys
with open(os.path.join(os.environ["HOME"], "calls", "chunk"), "a") as f:
    f.write("%d %d\n" % (sys.flags.ignore_environment, sys.flags.no_user_site))
PY
    t="$HOME/.claude/projects/-x-my-repo/$SID.jsonl"
    transcript "$t" "fix the parser"
    PYTHONPATH="$HOME/nowhere" run bash "$HOME/.claude/hooks/session-index-end.sh" 3>&- <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"$t\",\"cwd\":\"/x/my-repo\"}"
    [ "$status" -eq 0 ]
    for _ in $(seq 1 100); do
        [ -s "$HOME/calls/chunk" ] && break
        sleep 0.1
    done
    [ "$(cat "$HOME/calls/chunk")" = "1 1" ]
}

@test "SessionEnd keeps a transcript cwd that contains a newline whole" {
    t="$HOME/.claude/projects/-x-a-b/$SID.jsonl"
    mkdir -p "$(dirname "$t")"
    jq -nc '{type: "user", message: {role: "user", content: "fix the parser"}, cwd: "/x/a\nb"}' >"$t"
    run bash "$HOME/.claude/hooks/session-index-end.sh" <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"$t\"}"
    [ "$status" -eq 0 ]
    [ "$(q "SELECT project_path = '/x/a' || char(10) || 'b' FROM sessions WHERE session_id = '$SID';")" = 1 ]
}

@test "SessionEnd keeps the sessions-index first prompt when the summary is empty and the transcript has none" {
    d="$HOME/.claude/projects/-x-my-repo"
    mkdir -p "$d"
    jq -nc --arg sid "$SID" '{entries: [{sessionId: $sid, summary: "", firstPrompt: "Review parser", messageCount: 3}]}' >"$d/sessions-index.json"
    jq -nc '{type: "assistant", message: {role: "assistant", content: [{type: "text", text: "ok"}]}}' >"$d/$SID.jsonl"
    run bash "$HOME/.claude/hooks/session-index-end.sh" <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"$d/$SID.jsonl\",\"cwd\":\"/x/my-repo\"}"
    [ "$status" -eq 0 ]
    [ "$(q "SELECT first_prompt FROM sessions WHERE session_id = '$SID';")" = "Review parser" ]
}

@test "a recorded path that wins from a lower source takes the source with it, so the next sweep keeps it" {
    upsert "$SID" /work/foo/bar "" "sweep prompt" session-sweep
    upsert "$SID" /work/foo-bar "" "history prompt" history
    upsert "$SID" /work/foo/bar "" "sweep prompt 2" session-sweep
    [ "$(q "SELECT project_path FROM sessions WHERE session_id = '$SID';")" = "/work/foo-bar" ]
}

@test "SessionEnd reads a relative transcript name that starts with a dash" {
    d="$HOME/.claude/projects/-x-my-repo"
    transcript "$d/-t.jsonl" "fix the parser"
    cd "$d"
    run bash "$HOME/.claude/hooks/session-index-end.sh" <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"-t.jsonl\"}"
    [ "$status" -eq 0 ]
    [ "$(q "SELECT project_path || '|' || first_prompt FROM sessions WHERE session_id = '$SID';")" = "/x/my-repo|fix the parser" ]
}

# SessionEnd with no cwd recorded anywhere decodes the directory name. Written as 'sessions-index' that
# path ranked as a recorded cwd of the top source, so no later start hook could correct it.
# decoded_end_then_start [swept]: SessionEnd over a transcript with no cwd, then the session resumes.
decoded_end_then_start() {
    local t="$HOME/.claude/projects/-x-my-repo/$SID.jsonl"
    transcript "$t" "fix the parser today"
    jq -c 'del(.cwd)' "$t" >"$t.tmp" && mv "$t.tmp" "$t"
    [ "${1:-}" != swept ] || bash "$HOME/.claude/hooks/session-index-sweep.sh"
    bash "$HOME/.claude/hooks/session-index-end.sh" <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"$t\"}"
    [ "$(q "SELECT project_path FROM sessions WHERE session_id = '$SID';")" = "/x/my/repo" ] \
        || { echo "after SessionEnd: $(q "SELECT project_path FROM sessions WHERE session_id = '$SID';")"; return 1; }
    upsert "$SID" /x/my-repo "" "" session-start   # the session is resumed
    [ "$(q "SELECT project_path || '|' || project_name || '|' || first_prompt FROM sessions WHERE session_id = '$SID';")" = "/x/my-repo|my-repo|fix the parser today" ] \
        || { echo "after the resume: $(q "SELECT project_path FROM sessions WHERE session_id = '$SID';")"; return 1; }
}

@test "a path SessionEnd had to decode gives way to a cwd recorded later" {
    decoded_end_then_start
}

@test "a path the sweep decoded stays a decoded one through SessionEnd" {
    # The sweep is macOS-only (BSD stat -f, no GNU branch by design); CI runs it on macOS.
    [ "$(uname)" = Darwin ] || skip "the sweep is macOS-only"
    decoded_end_then_start swept
}

@test "SessionEnd's decoded path never replaces a recorded cwd its row lookup could not read" {
    local t="$HOME/.claude/projects/-x-my-repo/$SID.jsonl"
    upsert "$SID" /x/my-repo "" "" session-start
    transcript "$t" "fix the parser today"
    jq -c 'del(.cwd)' "$t" >"$t.tmp" && mv "$t.tmp" "$t"
    # The row lookup meets a busy index; every other statement reaches the real sqlite3.
    _write_stub sqlite3 <<'STUB'
case "$*" in *"SELECT project_path FROM sessions"*) echo "database is locked" >&2; exit 5 ;; esac
exec "$HOME/tools/sqlite3" "$@"
STUB
    run bash "$HOME/.claude/hooks/session-index-end.sh" <<<"{\"session_id\":\"$SID\",\"transcript_path\":\"$t\"}"
    [ "$status" -eq 0 ]
    grep -q "SELECT project_path FROM sessions" "$HOME/calls/sqlite3"
    [ "$(q "SELECT project_path || '|' || first_prompt FROM sessions WHERE session_id = '$SID';")" = "/x/my-repo|fix the parser today" ]
}
