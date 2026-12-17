#!/bin/bash
# SessionEnd hook — indexes the just-completed session.
# Reads session metadata from stdin JSON, looks up rich data from sessions-index.json.
# Performance target: <200ms.
set -euo pipefail

# Read stdin (hook provides JSON with session_id, transcript_path, cwd)
INPUT=$(cat)

SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)
CWD=$(echo "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)

# Fast exit if no session ID
[ -z "$SESSION_ID" ] && exit 0

# Resolve helpers — follow symlink to repo
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HELPERS="$SCRIPT_DIR/lib/session-index-helpers.sh"
if [ ! -f "$HELPERS" ]; then
    # Fallback: try the repo location directly
    HELPERS="$HOME/.claude/hooks/lib/session-index-helpers.sh"
fi
[ -f "$HELPERS" ] || exit 0
source "$HELPERS"

# Init DB (idempotent)
session_index_init_db

# Non-blocking lock — skip if backfill/tagger is running (hook must be <200ms)
if ! session_index_trylock; then
    session_index_log "Skipped indexing $SESSION_ID (lock held by another process)"
    exit 0
fi

# Derive project directory from transcript path or cwd
PROJECT_DIR=""
if [ -n "$TRANSCRIPT_PATH" ]; then
    PROJECT_DIR=$(dirname -- "$TRANSCRIPT_PATH")
elif [ -n "$CWD" ]; then
    # Encode cwd to project dir name: /Users/chrisren/Dev/foo → -Users-chrisren-Dev-foo
    encoded=$(echo "$CWD" | sed 's|/|-|g')
    PROJECT_DIR="$CLAUDE_PROJECTS_DIR/$encoded"
fi

# Derive project path from cwd; without one, from the cwd the transcript recorded, then from the
# row already indexed. Decoding the directory name turns every dash into a slash, so it comes last,
# and the row is then written as 'transcript', the source whose path the upsert ranks as decoded:
# under 'sessions-index' it would outrank every cwd recorded before or after it. The row lookup reads
# recorded paths only, for the same reason.
PATH_SOURCE=sessions-index
PROJECT_PATH="${CWD:-}"
if [ -z "$PROJECT_PATH" ] && [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
    # jq picks the first match itself, so a cwd holding a newline arrives whole.
    PROJECT_PATH=$(head -n 50 -- "$TRANSCRIPT_PATH" 2>/dev/null | \
        jq -rRn 'first(inputs | fromjson? | (.cwd? // empty) | strings | select(length > 0))' 2>/dev/null || true)
fi
if [ -z "$PROJECT_PATH" ]; then
    PROJECT_PATH=$(session_index_sql "SELECT project_path FROM sessions WHERE session_id = '$(echo "$SESSION_ID" | sed "s/'/''/g")' AND project_path NOT IN ('', 'unknown') AND $(_session_index_path_kind sessions) = 20 LIMIT 1;" 2>/dev/null || true)
fi
if [ -z "$PROJECT_PATH" ] && [ -n "$PROJECT_DIR" ]; then
    PATH_SOURCE=transcript
    dir_name=$(basename "$PROJECT_DIR")
    PROJECT_PATH=$(echo "$dir_name" | sed 's/^-/\//' | sed 's/-/\//g')
fi
PROJECT_NAME=$(session_index_project_name "${PROJECT_PATH:-unknown}")

# Try sessions-index.json first (richest source)
SUMMARY="" FIRST_PROMPT="" GIT_BRANCH="" CREATED_AT="" MODIFIED_AT="" MSG_COUNT=0
if [ -n "$PROJECT_DIR" ]; then
    ENTRY=$(session_index_lookup_sessions_index "$PROJECT_DIR" "$SESSION_ID" 2>/dev/null || echo "")
    if [ -n "$ENTRY" ]; then
        # One field per line (see the helper): empty fields and tabs inside a field keep their place.
        { IFS= read -r SUMMARY || true; IFS= read -r FIRST_PROMPT || true; IFS= read -r GIT_BRANCH || true
          IFS= read -r CREATED_AT || true; IFS= read -r MODIFIED_AT || true; IFS= read -r MSG_COUNT || true; } <<< "$ENTRY"
    fi
fi

# Fallback when sessions-index gave no first prompt: extract from transcript first lines
if [ -z "$FIRST_PROMPT" ] && [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
    # First user message from transcript JSONL: content is a string or an array of parts, of
    # which only text parts count. Tool results and <command> wrappers are skipped, as in
    # session_index_extract_context.
    FIRST_PROMPT=$(head -n 50 -- "$TRANSCRIPT_PATH" 2>/dev/null | \
        jq -rR 'fromjson? | select(.type? == "user") | (.message.content // "")
            | (if type == "array" then [.[] | select(type == "object" and .type == "text") | .text // ""] | join(" ") else tostring end)
            | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" ")
            | select(length > 0 and (startswith("<") | not))' 2>/dev/null | \
        head -1 | cut -c1-500 || true)
fi

# Defaults
NOW=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
[ -z "$CREATED_AT" ] && CREATED_AT="$NOW"
[ -z "$MODIFIED_AT" ] && MODIFIED_AT="$NOW"
[ -z "$MSG_COUNT" ] || [ "$MSG_COUNT" = "null" ] && MSG_COUNT=0

# Extract context text from transcript (first 5 user messages)
CONTEXT_TEXT=""
if [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
    CONTEXT_TEXT=$(session_index_extract_context "$TRANSCRIPT_PATH" 5)
fi

# Extract enriched data (assistant text, file paths, commands)
ASSISTANT_TEXT="" FILES_CHANGED="" COMMANDS_RUN=""
if [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
    ENRICHED=$(session_index_extract_enriched "$TRANSCRIPT_PATH")
    { IFS= read -r ASSISTANT_TEXT || true; IFS= read -r FILES_CHANGED || true; IFS= read -r COMMANDS_RUN || true; } <<< "$ENRICHED"
fi

# Extract keywords
KEYWORDS=$(session_index_extract_keywords "$SUMMARY $FIRST_PROMPT $CONTEXT_TEXT")

# Upsert
session_index_upsert_with_fts \
    "$SESSION_ID" \
    "$PROJECT_PATH" \
    "$PROJECT_NAME" \
    "$SUMMARY" \
    "$FIRST_PROMPT" \
    "$GIT_BRANCH" \
    "$CREATED_AT" \
    "$MODIFIED_AT" \
    "$MSG_COUNT" \
    "" \
    "$KEYWORDS" \
    "$PATH_SOURCE" \
    "$CONTEXT_TEXT" \
    "$ASSISTANT_TEXT" \
    "$FILES_CHANGED" \
    "$COMMANDS_RUN" \
    ""

session_index_log "Indexed session $SESSION_ID ($PROJECT_NAME, ${MSG_COUNT} msgs)"

# Chunk this session for --deep-search now rather than at the next full backfill. Detached so the
# hook stays fast; output goes to the log and a failure is left for backfill to retry. The chunker
# takes no index lock of its own, so release ours first and keep the child off fd 9, where a held
# flock would otherwise outlive this hook. Only an id the chunker cannot read as an option (one
# starting with a dash, such as --backfill, would chunk every session), and -E -s so PYTHONPATH and
# user site-packages cannot shadow its imports.
CHUNK_SCRIPT="$HOME/.claude/bin/session-index-chunk.py"
CHUNK_ID_OK=0
case "$SESSION_ID" in
    -* | *[!0-9A-Za-z_-]*) ;;
    *) CHUNK_ID_OK=1 ;;
esac
if [ "$CHUNK_ID_OK" = 1 ] && [ -f "$CHUNK_SCRIPT" ] && [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
    session_index_unlock
    nohup python3 -E -s "$CHUNK_SCRIPT" "$SESSION_ID" --transcript="$TRANSCRIPT_PATH" \
        </dev/null >>"$SESSION_INDEX_LOG" 2>&1 9>&- &
fi
exit 0
