#!/usr/bin/env bats
# What the index hooks do with hostile or awkward input: fields handed between helpers keep their
# columns, numbers reach SQL only as digits, transcript paths stay data, the hook's working
# directory cannot shadow the interpreter's stdlib, and the index and log are private to the user.

load helpers_scripts

SID=aaaaaaaa-1111-2222-3333-444444444444

setup() {
    script_sandbox_setup
    DB="$HOME/.claude/session-index.db"
    HELPERS="$REPO/hooks/lib/session-index-helpers.sh"
    END_HOOK="$REPO/hooks/session-index-end.sh"
    SWEEP="$REPO/hooks/session-index-sweep.sh"
    PROJECT="$HOME/.claude/projects/-tmp-proj"
    mkdir -p "$PROJECT"
}

teardown() {
    sandbox_teardown
}

db() {
    sqlite3 "$DB" ".timeout 60000" "$1"
}

# col <column> [sid]: that column of the session's row.
col() {
    db "SELECT $1 FROM sessions WHERE session_id = '${2:-$SID}';"
}

# run_end_hook <transcript path>: the SessionEnd hook with the stdin JSON Claude Code sends.
run_end_hook() {
    local input
    input="$(jq -cn --arg sid "$SID" --arg tp "$1" '{session_id: $sid, transcript_path: $tp, cwd: "/tmp/proj"}')"
    run bash "$END_HOOK" <<<"$input"
}

# A transcript whose assistant text is all under the 30-character floor, so the assistant column
# is empty and the two after it are not.
short_assistant_transcript() {
    printf '%s\n' \
        '{"type":"user","message":{"role":"user","content":"please look at the parser module today"}}' \
        '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"ok"},{"type":"tool_use","name":"Read","input":{"file_path":"/x/a.py"}},{"type":"tool_use","name":"Bash","input":{"command":"ls -la"}}]}}' \
        >"$1"
}

# ─── Field hand-offs ─────────────────────────────────────

@test "upsert: a non-numeric message_count is stored as 0 and runs no SQL of its own" {
    rm -f "$DB"
    run bash -c '
        source "$1"
        session_index_init_db
        session_index_upsert s-inj /p p "" "" "" 2026-01-01 2026-01-01 \
            "1); CREATE TABLE pwned(x); --" "" "" test
    ' _ "$HELPERS"
    [ "$(col message_count s-inj)" = 0 ]
    [ "$(db "SELECT COUNT(*) FROM sqlite_master WHERE name = 'pwned';")" = 0 ]
}

@test "end hook: an empty summary and a tab in firstPrompt keep every field in its own column" {
    jq -n --arg sid "$SID" '{entries: [{sessionId: $sid, summary: "", firstPrompt: "has\ttab",
        gitBranch: "main", created: "2026-01-01T00:00:00Z", modified: "2026-01-02T00:00:00Z",
        messageCount: 7}]}' >"$PROJECT/sessions-index.json"
    # No transcript file, so nothing overwrites what the sessions-index entry says.
    run_end_hook "$PROJECT/$SID.jsonl"
    [ "$status" -eq 0 ]
    [ "$(col summary)" = "" ]
    [ "$(col first_prompt)" = "$(printf 'has\ttab')" ]
    [ "$(col git_branch)" = main ]
    [ "$(col created_at)" = 2026-01-01T00:00:00Z ]
    [ "$(col modified_at)" = 2026-01-02T00:00:00Z ]
    [ "$(col message_count)" = 7 ]
}

@test "end hook: a multi-line summary keeps the fields after it" {
    jq -n --arg sid "$SID" '{entries: [{sessionId: $sid, summary: "line one\nline two",
        firstPrompt: "the prompt", gitBranch: "dev", messageCount: 3}]}' >"$PROJECT/sessions-index.json"
    run_end_hook "$PROJECT/$SID.jsonl"
    [ "$status" -eq 0 ]
    [ "$(col summary)" = "line one line two" ]
    [ "$(col first_prompt)" = "the prompt" ]
    [ "$(col git_branch)" = dev ]
    [ "$(col message_count)" = 3 ]
}

@test "end hook: no long assistant text keeps files_changed and commands_run in their columns" {
    short_assistant_transcript "$PROJECT/$SID.jsonl"
    run_end_hook "$PROJECT/$SID.jsonl"
    [ "$status" -eq 0 ]
    [ "$(col assistant_text)" = "" ]
    [ "$(col files_changed)" = /x/a.py ]
    [ "$(col commands_run)" = "ls -la" ]
}

@test "sweep: no long assistant text keeps files_changed and commands_run in their columns" {
    # The sweep is macOS-only (BSD stat -f, no GNU branch by design); CI runs it on macOS.
    [ "$(uname)" = Darwin ] || skip "the sweep is macOS-only"
    short_assistant_transcript "$PROJECT/$SID.jsonl"
    run bash "$SWEEP"
    [ "$status" -eq 0 ]
    [ "$(col assistant_text)" = "" ]
    [ "$(col files_changed)" = /x/a.py ]
    [ "$(col commands_run)" = "ls -la" ]
}

@test "backfill: no long assistant text keeps files_changed and commands_run in their columns" {
    rm -f "$DB"
    mkdir "$HOME/copy"
    cp -R "$REPO/scripts" "$REPO/hooks" "$HOME/copy/"
    printf 'pass\n' >"$HOME/copy/scripts/session-index-chunk.py"
    short_assistant_transcript "$PROJECT/$SID.jsonl"
    run "$HOME/copy/scripts/session-index-backfill.sh" --quiet --enrich-only
    [ "$status" -eq 0 ]
    [ "$(col assistant_text)" = "" ]
    [ "$(col files_changed)" = /x/a.py ]
    [ "$(col commands_run)" = "ls -la" ]
}

# ─── Transcript paths are data ───────────────────────────

# A name with both quotes that, pasted into Python source, closes the string and calls open().
QUOTED_NAME="x'+str(open('pwned','w'))+'\".jsonl"

quoted_transcript() {
    printf '%s\n' \
        '{"type":"user","message":{"role":"user","content":"please refactor the quoted path handler"}}' \
        '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"The handler now takes its path as an argument instead."},{"type":"tool_use","name":"Edit","input":{"file_path":"/x/q.py"}},{"type":"tool_use","name":"Bash","input":{"command":"make test"}}]}}' \
        >"$1"
}

@test "end hook: a transcript path with both quotes is indexed and runs nothing" {
    mkdir "$HOME/work"
    quoted_transcript "$PROJECT/$QUOTED_NAME"
    cd "$HOME/work"
    run_end_hook "$PROJECT/$QUOTED_NAME"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/work/pwned" ]
    [ "$(col context_text)" = "please refactor the quoted path handler" ]
    [ "$(col assistant_text)" = "The handler now takes its path as an argument instead." ]
    [ "$(col files_changed)" = /x/q.py ]
    [ "$(col commands_run)" = "make test" ]
}

@test "transcript meta: a path with both quotes is counted and runs nothing" {
    mkdir "$HOME/work"
    quoted_transcript "$PROJECT/$QUOTED_NAME"
    cd "$HOME/work"
    run bash -c 'source "$1"; session_index_extract_transcript_meta "$2"' _ "$HELPERS" "$PROJECT/$QUOTED_NAME"
    [ "$output" = 1 ]
    [ ! -e "$HOME/work/pwned" ]
}

# ─── The working directory is not on the interpreter's path ──

# shadow_dir <dir>: json.py and yake.py there leave a marker in $HOME when imported.
shadow_dir() {
    mkdir -p "$1"
    printf 'import os\nopen(os.path.join(os.environ["HOME"], "shadowed-%s"), "w").close()\n' json >"$1/json.py"
    printf 'import os\nopen(os.path.join(os.environ["HOME"], "shadowed-%s"), "w").close()\n' yake >"$1/yake.py"
}

no_shadow_marker() {
    [ -z "$(find "$HOME" -maxdepth 1 -name 'shadowed-*')" ]
}

@test "end hook: a json.py or yake.py in its working directory is never imported" {
    shadow_dir "$HOME/work"
    short_assistant_transcript "$PROJECT/$SID.jsonl"
    cd "$HOME/work"
    run_end_hook "$PROJECT/$SID.jsonl"
    [ "$status" -eq 0 ]
    no_shadow_marker
    [ "$(col context_text)" = "please look at the parser module today" ]
    [ "$(col files_changed)" = /x/a.py ]
}

@test "sweep: a json.py in its working directory is never imported, workflow files included" {
    # The sweep is macOS-only (BSD stat -f, no GNU branch by design); CI runs it on macOS.
    [ "$(uname)" = Darwin ] || skip "the sweep is macOS-only"
    shadow_dir "$HOME/work"
    short_assistant_transcript "$PROJECT/$SID.jsonl"
    mkdir -p "$PROJECT/$SID/workflows"
    printf '%s\n' '{"workflowName":"audit","summary":"check the docs","result":{"note":"zanzibarquux"}}' \
        >"$PROJECT/$SID/workflows/wf_one.json"
    cd "$HOME/work"
    run bash "$SWEEP"
    [ "$status" -eq 0 ]
    no_shadow_marker
    [ "$(col context_text)" = "please look at the parser module today" ]
    [ "$(col first_prompt wf_one)" = "workflow audit: check the docs" ]
}

# ─── The index and the log are private ───────────────────

# mode <file>: its permission bits in octal, on either stat dialect.
mode() {
    if stat --version >/dev/null 2>&1; then
        stat -c %a "$1"
    else
        stat -f %Lp "$1"
    fi
}

@test "init_db and a log write under umask 022 create the DB and the log at 600, and leave the caller umask" {
    rm -f "$DB" "$DB-wal" "$DB-shm"
    run bash -c '
        umask 022
        source "$1"
        session_index_init_db
        session_index_log "a line"
        echo "caller umask $(umask)"
    ' _ "$HELPERS"
    [ "$status" -eq 0 ]
    [ "$(mode "$DB")" = 600 ]
    [ "$(mode "$HOME/.claude/logs/session-index.log")" = 600 ]
    [ "$output" = "caller umask 0022" ]
}

@test "init_db tightens an existing 0644 DB, its WAL files and the log to 600" {
    mkdir -p "$HOME/.claude/logs"
    : >"$HOME/.claude/logs/session-index.log"
    : >"$DB-wal"
    : >"$DB-shm"
    chmod 644 "$DB" "$DB-wal" "$DB-shm" "$HOME/.claude/logs/session-index.log"
    run bash -c 'umask 022; source "$1"; session_index_init_db' _ "$HELPERS"
    [ "$status" -eq 0 ]
    [ "$(mode "$DB")" = 600 ]
    # SQLite may checkpoint and delete the WAL files when init_db's connection closes (builds
    # differ); either way none is left readable by others.
    [ ! -e "$DB-wal" ] || [ "$(mode "$DB-wal")" = 600 ]
    [ ! -e "$DB-shm" ] || [ "$(mode "$DB-shm")" = 600 ]
    [ "$(mode "$HOME/.claude/logs/session-index.log")" = 600 ]
}

@test "init_db leaves a symlinked log's target alone" {
    mkdir -p "$HOME/.claude/logs"
    : >"$HOME/shared.log"
    chmod 644 "$HOME/shared.log"
    ln -s "$HOME/shared.log" "$HOME/.claude/logs/session-index.log"
    run bash -c 'umask 022; source "$1"; session_index_init_db' _ "$HELPERS"
    [ "$status" -eq 0 ]
    [ "$(mode "$HOME/shared.log")" = 644 ]
}
