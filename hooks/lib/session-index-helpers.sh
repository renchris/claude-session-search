#!/bin/bash
# Shared functions for session search indexing.
# Source: . "$(dirname "$0")/lib/session-index-helpers.sh"
# Or:    . "$REPO_DIR/hooks/lib/session-index-helpers.sh"

SESSION_INDEX_DB="$HOME/.claude/session-index.db"
SESSION_INDEX_LOG="$HOME/.claude/logs/session-index.log"
CLAUDE_PROJECTS_DIR="$HOME/.claude/projects"
CLAUDE_HISTORY="$HOME/.claude/history.jsonl"

# Resolve repo root (follows symlink if helpers are symlinked from ~/.claude/hooks/)
_helpers_real=$(readlink "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")
if [[ "$_helpers_real" == /* ]]; then
    SESSION_SEARCH_REPO="$(cd "$(dirname "$(dirname "$(dirname "$_helpers_real")")")" && pwd)"
else
    SESSION_SEARCH_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fi
SESSION_SEARCH_PYTHON_DEPS="$SESSION_SEARCH_REPO/.python-deps"
export SESSION_SEARCH_PYTHON_DEPS

# ─── Logging ───────────────────────────────────────────────

# The log names sessions and paths, so a new one is created private to the user (umask 077 in a
# subshell, so the caller's umask is untouched). session_index_init_db tightens an existing one.
session_index_log() {
    local msg="$1"
    (
        umask 077
        mkdir -p "$(dirname "$SESSION_INDEX_LOG")"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $msg" >> "$SESSION_INDEX_LOG"
    )
}

# ─── Safe SQLite Wrapper ──────────────────────────────────
# Every sqlite3 CLI invocation MUST use this wrapper to ensure busy_timeout
# is set. Raw `sqlite3 "$SESSION_INDEX_DB"` spawns a fresh process with 0ms
# timeout, causing SQLITE_BUSY crashes under concurrent access.
#
# Usage:
#   session_index_sql "SELECT COUNT(*) FROM sessions;"
#   session_index_sql <<'SQL'
#   INSERT INTO sessions (...) VALUES (...);
#   SQL
#
# A DB still locked after the timeout returns 5 on every sqlite3 build. 3.43 exits 5 itself;
# 3.53 and 3.54 (Homebrew, the macOS CI runner; measured) exit 1 and print "database is locked",
# so that text is mapped to 5, which session_index_retry_busy and backfill's exit code rely on.

SESSION_INDEX_BUSY_TIMEOUT="${SESSION_INDEX_BUSY_TIMEOUT:-5000}"

session_index_sql() {
    local sql rc=0 err
    if [ $# -gt 0 ]; then
        sql="$1"
    else
        # Read SQL from stdin (heredoc)
        sql=$(cat)
    fi
    # stdout passes straight through fd 3; only stderr is captured, then re-printed.
    { err="$(sqlite3 "$SESSION_INDEX_DB" ".timeout $SESSION_INDEX_BUSY_TIMEOUT" "$sql" 2>&1 1>&3 3>&-)" || rc=$?; } 3>&1
    [ -z "$err" ] || printf '%s\n' "$err" >&2
    case "$rc:$err" in
        0:* | 5:*) ;;
        *"database is locked"*) rc=5 ;;
    esac
    return "$rc"
}

# ─── Retry on a Locked DB ─────────────────────────────────
# session_index_retry_busy CMD [ARGS...]: runs CMD, again with backoff while it exits 5, which is
# what session_index_sql exits with when the DB stays locked past the busy timeout. Returns CMD's last
# status, so a spent budget still fails its caller. Runs CMD in a condition, where errexit is off,
# so CMD has to return its own failure. CMD runs in this shell, so state it sets survives.
#
# The notice prints once, then clears itself. A caller silences it by setting it empty.
SESSION_INDEX_RETRY_ATTEMPTS=4
SESSION_INDEX_RETRY_NOTICE="Retrying automatically…"

session_index_retry_busy() {
    local attempt=1 delay=1 rc
    while :; do
        rc=0
        "$@" || rc=$?
        if [ "$rc" != 5 ] || [ "$attempt" -ge "$SESSION_INDEX_RETRY_ATTEMPTS" ]; then
            return "$rc"
        fi
        if [ -n "$SESSION_INDEX_RETRY_NOTICE" ]; then
            printf '%s\n' "$SESSION_INDEX_RETRY_NOTICE" >&2
            SESSION_INDEX_RETRY_NOTICE=""
        fi
        sleep "$delay"
        attempt=$((attempt + 1))
        delay=$((delay * 2))
    done
}

# ─── Portable date and stat ───────────────────────────────
# Each dialect is picked once at load: `--version` exits 1 on BSD. Never chain
# `stat -f ... || stat -c ...`, because GNU `stat -f` prints a filesystem dump before it fails.
_SESSION_INDEX_DATE_DIALECT=bsd
if date --version >/dev/null 2>&1; then
    _SESSION_INDEX_DATE_DIALECT=gnu
fi
_SESSION_INDEX_STAT_DIALECT=bsd
if stat --version >/dev/null 2>&1; then
    _SESSION_INDEX_STAT_DIALECT=gnu
fi

# session_index_date_to_epoch YYYY-MM-DDTHH:MM:SS: the epoch of that UTC time. Fails if unreadable.
session_index_date_to_epoch() {
    if [ "$_SESSION_INDEX_DATE_DIALECT" = gnu ]; then
        date -u -d "$1" +%s
    else
        TZ=UTC date -jf "%Y-%m-%dT%H:%M:%S" "$1" +%s
    fi
}

# session_index_epoch_to_iso EPOCH: that time as UTC ISO 8601.
session_index_epoch_to_iso() {
    if [ "$_SESSION_INDEX_DATE_DIALECT" = gnu ]; then
        date -u -d "@$1" +"%Y-%m-%dT%H:%M:%SZ"
    else
        date -r "$1" -u +"%Y-%m-%dT%H:%M:%SZ"
    fi
}

# session_index_file_epoch FILE: the file's mtime as an epoch.
session_index_file_epoch() {
    if [ "$_SESSION_INDEX_STAT_DIALECT" = gnu ]; then
        stat -c %Y "$1"
    else
        stat -f %m "$1"
    fi
}

# session_index_file_mtime_iso FILE: the file's mtime on one line. Local time labelled Z on both
# dialects: the mislabel is a known defect, kept so a re-run stores the same value.
session_index_file_mtime_iso() {
    if [ "$_SESSION_INDEX_STAT_DIALECT" = gnu ]; then
        local epoch
        epoch=$(stat -c %Y "$1") || return 1
        date -d "@$epoch" +"%Y-%m-%dT%H:%M:%SZ"
    else
        stat -f "%Sm" -t "%Y-%m-%dT%H:%M:%SZ" "$1"
    fi
}

# ─── Script-Level Lock ────────────────────────────────────
# Prevents concurrent heavy writers (backfill, tagger) from conflicting.
# Hooks use non-blocking mode and skip if locked.
#
# Usage:
#   session_index_lock         # blocking — waits for lock (backfill/tagger)
#   session_index_trylock      # non-blocking — returns 1 if locked (hooks)
#   session_index_unlock       # release (called automatically on EXIT)

SESSION_INDEX_LOCKFILE="$HOME/.claude/session-index.lock"
_SESSION_INDEX_LOCK_FD=""

session_index_lock() {
    mkdir -p "$(dirname "$SESSION_INDEX_LOCKFILE")"
    exec 9>"$SESSION_INDEX_LOCKFILE"
    _SESSION_INDEX_LOCK_FD=9
    if ! flock -x 9 2>/dev/null; then
        # flock not available on some macOS — fall back to mkdir lock
        local _attempts=0
        while ! mkdir "$SESSION_INDEX_LOCKFILE.d" 2>/dev/null; do
            _attempts=$((_attempts + 1))
            if [ "$_attempts" -ge 300 ]; then
                session_index_log "Lock timeout after 300s, proceeding anyway"
                return 0
            fi
            sleep 1
        done
        _SESSION_INDEX_LOCK_FD="mkdir"
    fi
    trap 'session_index_unlock' EXIT
}

session_index_trylock() {
    mkdir -p "$(dirname "$SESSION_INDEX_LOCKFILE")"
    exec 9>"$SESSION_INDEX_LOCKFILE"
    if command -v flock >/dev/null 2>&1; then
        # A failed flock -n is a held lock here. Taking the mkdir lock too would let two holders in.
        if flock -n -x 9 2>/dev/null; then
            _SESSION_INDEX_LOCK_FD=9
            trap 'session_index_unlock' EXIT
            return 0
        fi
        return 1
    fi
    if mkdir "$SESSION_INDEX_LOCKFILE.d" 2>/dev/null; then
        _SESSION_INDEX_LOCK_FD="mkdir"
        trap 'session_index_unlock' EXIT
        return 0
    fi
    return 1
}

session_index_unlock() {
    if [ "$_SESSION_INDEX_LOCK_FD" = "mkdir" ]; then
        rmdir "$SESSION_INDEX_LOCKFILE.d" 2>/dev/null || true
    elif [ -n "$_SESSION_INDEX_LOCK_FD" ]; then
        flock -u "$_SESSION_INDEX_LOCK_FD" 2>/dev/null || true
        exec 9>&- 2>/dev/null || true
    fi
    _SESSION_INDEX_LOCK_FD=""
}

# ─── Database Init ─────────────────────────────────────────
# Uses standalone FTS5 (no content= sync) to avoid SQLite trigger restrictions.
# FTS is rebuilt after bulk operations and kept in sync manually on single upserts.
#
# init_db runs outside the index lock on every SessionStart stub, SessionEnd, sweep tick and
# backfill (~1,500×/day), so its migration path is the dangerous part. It used to probe each
# column with a raw, timeout-less `PRAGMA table_info` whose FAILURE read as "column missing"; the
# migration heredoc then ran without -bail, its ALTER failed on the duplicate column, and the
# `DROP TABLE sessions_fts` after it still succeeded — leaving 40 of 9,422 sessions searchable on
# the live index. Now:
#   - PRAGMA user_version gates the hot path: a stamped DB skips every probe and DDL.
#   - A failed read (user_version or the column probe) skips every migration. It is never
#     evidence that a column is missing.
#   - A genuinely missing column is migrated in ONE -bail transaction that also re-creates and
#     repopulates sessions_fts, so no failure can leave the FTS dropped.
#
# Bump SESSION_INDEX_SCHEMA_VERSION whenever SCHEMA or the migration below changes, or existing
# DBs will never see the change. claude-infrastructure carries a copy of this function over the
# SAME DB file, so the two constants must stay equal.
SESSION_INDEX_SCHEMA_VERSION=1

# Returns 0 when the columns are verified present or were migrated; 1 when nothing could be
# verified (logged) — the caller must then not stamp user_version.
_session_index_migrate_columns() {
    local cols rc=0
    cols=$(session_index_sql "SELECT name FROM pragma_table_info('sessions');" 2>/dev/null) || rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$cols" ]; then
        session_index_log "init_db probe failed rc=$rc — skipping every migration (a failed read is not a missing column)"
        return 1
    fi

    local c ddl="" added=""
    for c in context_text assistant_text files_changed commands_run search_aliases; do
        if ! printf '%s\n' "$cols" | grep -qx "$c"; then
            ddl="${ddl}ALTER TABLE sessions ADD COLUMN $c TEXT NOT NULL DEFAULT '';
"
            added="$added $c"
        fi
    done
    [ -n "$added" ] || return 0

    # Logged BEFORE the DDL: errexit callers used to die between the DDL and the log line, which
    # is why the last "Migrated" entry on the live box predates months of silent DROPs.
    session_index_log "Migrated: adding${added} and rebuilding sessions_fts in one transaction"
    # The sessions_fts definition must match SCHEMA below.
    sqlite3 -bail "$SESSION_INDEX_DB" >/dev/null 2>&1 <<SQL || rc=$?
.timeout $SESSION_INDEX_BUSY_TIMEOUT
BEGIN IMMEDIATE;
${ddl}DROP TABLE IF EXISTS sessions_fts;
CREATE VIRTUAL TABLE sessions_fts USING fts5(
    session_id, summary, first_prompt, tags, keywords, project_name, context_text,
    assistant_text, files_changed, commands_run, search_aliases,
    tokenize='porter unicode61 remove_diacritics 1',
    prefix='2 3'
);
INSERT INTO sessions_fts (session_id, summary, first_prompt, tags, keywords, project_name, context_text, assistant_text, files_changed, commands_run, search_aliases)
    SELECT session_id, summary, first_prompt, tags, keywords, project_name, context_text, assistant_text, files_changed, commands_run, search_aliases FROM sessions;
COMMIT;
SQL
    if [ "$rc" -eq 0 ]; then
        session_index_log "Migration committed:${added}"
        return 0
    fi
    # -bail stops at the first error and closing the connection rolls the transaction back, so
    # the DB is exactly as it was: sessions_fts was not dropped.
    session_index_log "Migration FAILED rc=$rc — rolled back, sessions_fts untouched"
    return 1
}

session_index_init_db() {
    mkdir -p "$(dirname "$SESSION_INDEX_DB")"

    # The index and the log hold prompt text: 600 whatever umask created them. Before the hot-path
    # return below, so a DB made 644 by an older version is tightened on its next call. SQLite
    # gives a new -wal/-shm the DB's own mode; existing ones are tightened here too. A symlink is
    # skipped: chmod follows it, and its target may be a file the user shares on purpose.
    local _f
    for _f in "$SESSION_INDEX_DB" "$SESSION_INDEX_DB-wal" "$SESSION_INDEX_DB-shm" "$SESSION_INDEX_LOG"; do
        if [ -f "$_f" ] && [ ! -L "$_f" ]; then
            chmod 600 "$_f" 2>/dev/null || true
        fi
    done

    local verified=1
    if [ -f "$SESSION_INDEX_DB" ]; then
        # ONE read answers both questions the hot path needs: is the DB stamped, and does
        # sessions_fts still exist. The stamp alone is not enough: skipping the idempotent
        # CREATE-IF-NOT-EXISTS pass on a stamped DB left a sessions_fts dropped by anything else
        # missing forever (every later FTS upsert fails). Same fix as claude-infrastructure's copy.
        local uv fts row rc=0
        row=$(session_index_sql "SELECT (SELECT user_version FROM pragma_user_version) || '|' || (SELECT COUNT(*) FROM sqlite_master WHERE name = 'sessions_fts');" 2>/dev/null) || rc=$?
        uv="${row%%|*}"; fts="${row#*|}"
        if [ "$rc" -ne 0 ] || ! [[ "$uv" =~ ^[0-9]+$ ]] || ! [[ "$fts" =~ ^[0-9]+$ ]]; then
            session_index_log "init_db user_version read failed rc=$rc — skipping every migration"
            verified=0
        elif [ "$uv" -ge "$SESSION_INDEX_SCHEMA_VERSION" ] && [ "$fts" -ge 1 ]; then
            return 0
        elif [ "$uv" -ge "$SESSION_INDEX_SCHEMA_VERSION" ]; then
            # Stamped but sessions_fts is gone: fall through to the non-destructive schema pass.
            session_index_log "init_db: sessions_fts missing on a stamped DB — re-creating it via the schema pass"
        elif ! _session_index_migrate_columns; then
            verified=0
        fi
    fi

    # umask 077 in a subshell: a DB this creates starts at 600 and the caller's umask is untouched.
    (umask 077 && sqlite3 "$SESSION_INDEX_DB" >/dev/null) <<'SCHEMA'
PRAGMA journal_mode=WAL;
PRAGMA synchronous=NORMAL;
PRAGMA busy_timeout=1000;

CREATE TABLE IF NOT EXISTS sessions (
    session_id    TEXT PRIMARY KEY,
    project_path  TEXT NOT NULL,
    project_name  TEXT NOT NULL,
    summary       TEXT NOT NULL DEFAULT '',
    first_prompt  TEXT NOT NULL DEFAULT '',
    context_text  TEXT NOT NULL DEFAULT '',
    assistant_text TEXT NOT NULL DEFAULT '',
    files_changed  TEXT NOT NULL DEFAULT '',
    commands_run   TEXT NOT NULL DEFAULT '',
    search_aliases TEXT NOT NULL DEFAULT '',
    git_branch    TEXT NOT NULL DEFAULT '',
    created_at    TEXT NOT NULL,
    modified_at   TEXT NOT NULL,
    message_count INTEGER NOT NULL DEFAULT 0,
    tags          TEXT NOT NULL DEFAULT '',
    keywords      TEXT NOT NULL DEFAULT '',
    source        TEXT NOT NULL DEFAULT 'unknown',
    indexed_at    TEXT NOT NULL,
    tagged_at     TEXT DEFAULT NULL
);

CREATE VIRTUAL TABLE IF NOT EXISTS sessions_fts USING fts5(
    session_id, summary, first_prompt, tags, keywords, project_name, context_text,
    assistant_text, files_changed, commands_run, search_aliases,
    tokenize='porter unicode61 remove_diacritics 1',
    prefix='2 3'
);

CREATE TABLE IF NOT EXISTS synonyms (
    term      TEXT NOT NULL,
    expansion TEXT NOT NULL,
    category  TEXT,
    PRIMARY KEY (term, expansion)
);

CREATE TABLE IF NOT EXISTS search_log (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    query         TEXT,
    result_count  INTEGER,
    selected_id   TEXT,
    selected_rank INTEGER,
    pipeline_ms   INTEGER,
    created_at    TEXT DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS session_chunks (
    chunk_id      TEXT PRIMARY KEY,
    session_id    TEXT NOT NULL,
    chunk_index   INTEGER NOT NULL,
    start_turn    INTEGER NOT NULL,
    end_turn      INTEGER NOT NULL,
    user_text     TEXT NOT NULL DEFAULT '',
    assistant_text TEXT NOT NULL DEFAULT '',
    files_mentioned TEXT NOT NULL DEFAULT '',
    commands_mentioned TEXT NOT NULL DEFAULT '',
    UNIQUE(session_id, chunk_index)
);
CREATE INDEX IF NOT EXISTS idx_chunks_session ON session_chunks(session_id);

CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
    chunk_id, session_id, user_text, assistant_text, files_mentioned, commands_mentioned,
    tokenize='porter unicode61 remove_diacritics 1',
    prefix='2 3'
);
SCHEMA

    # Stamp only a DB whose columns were verified this call; an unverified one is probed again
    # next time rather than skipped forever.
    if [ "$verified" = 1 ]; then
        session_index_sql "PRAGMA user_version = $SESSION_INDEX_SCHEMA_VERSION;" >/dev/null 2>&1 \
            || session_index_log "init_db user_version stamp failed rc=$? — will re-probe next call"
    fi
    return 0
}

# ─── Upsert Session ───────────────────────────────────────

# Source priority, highest wins on conflict (README "Where the data comes from"). The only place the
# order lives: source names do not sort into it. The start stub, the sweeps and backfill's
# transcript rows share a rank, so a sweep keeps refreshing a live session's content.
_session_index_source_rank() {
    printf "(CASE %s.source WHEN 'sessions-index' THEN 4 WHEN 'session-start' THEN 3 WHEN 'session-sweep' THEN 3 WHEN 'workflow-sweep' THEN 3 WHEN 'transcript' THEN 3 WHEN 'history' THEN 2 WHEN 'history-legacy' THEN 1 ELSE 0 END)" "$1"
}

# Kind of path a source writes: 10 for one decoded from a projects directory name (every dash read
# as a slash), 20 for a recorded cwd.
_session_index_path_kind() {
    printf "(CASE WHEN %s.source IN ('session-sweep', 'workflow-sweep', 'transcript') THEN 10 ELSE 20 END)" "$1"
}

# Rank of a row's project_path: a recorded cwd beats a decoded path whatever the sources' ranks, and
# either beats an empty or unknown one. `source` moves to a winning source of the same kind, or to
# any source whose path of the other kind wins, so it always says which kind of path the row holds.
_session_index_path_rank() {
    printf "(CASE WHEN %s.project_path IN ('', 'unknown') THEN 0 ELSE %s END + %s)" \
        "$1" "$(_session_index_path_kind "$1")" "$(_session_index_source_rank "$1")"
}

# Prints the upsert statement for one row without running it, so a caller can put it in a
# transaction with other statements. Arguments as for session_index_upsert.
_session_index_upsert_sql() {
    local session_id="$1"
    local project_path="$2"
    local project_name="$3"
    local summary="$4"
    local first_prompt="$5"
    local git_branch="$6"
    local created_at="$7"
    local modified_at="$8"
    local message_count="$9"
    local tags="${10}"
    local keywords="${11}"
    local source="${12}"
    local context_text="${13:-}"
    local assistant_text="${14:-}"
    local files_changed="${15:-}"
    local commands_run="${16:-}"
    local search_aliases="${17:-}"
    local now wins path_wins same_kind
    now=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    # The one column pasted into the SQL unquoted, so it gets there only as digits.
    case "$message_count" in
        '' | *[!0-9]*) message_count=0 ;;
    esac
    wins="$(_session_index_source_rank excluded) >= $(_session_index_source_rank sessions)"
    path_wins="$(_session_index_path_rank excluded) >= $(_session_index_path_rank sessions)"
    same_kind="$(_session_index_path_kind excluded) = $(_session_index_path_kind sessions)"

    cat <<SQL
INSERT INTO sessions (session_id, project_path, project_name, summary, first_prompt,
    context_text, assistant_text, files_changed, commands_run, search_aliases,
    git_branch, created_at, modified_at, message_count, tags, keywords, source, indexed_at)
VALUES (
    '$(echo "$session_id" | sed "s/'/''/g")',
    '$(echo "$project_path" | sed "s/'/''/g")',
    '$(echo "$project_name" | sed "s/'/''/g")',
    '$(echo "$summary" | sed "s/'/''/g")',
    '$(echo "$first_prompt" | sed "s/'/''/g")',
    '$(echo "$context_text" | sed "s/'/''/g")',
    '$(echo "$assistant_text" | sed "s/'/''/g")',
    '$(echo "$files_changed" | sed "s/'/''/g")',
    '$(echo "$commands_run" | sed "s/'/''/g")',
    '$(echo "$search_aliases" | sed "s/'/''/g")',
    '$(echo "$git_branch" | sed "s/'/''/g")',
    '$(echo "$created_at" | sed "s/'/''/g")',
    '$(echo "$modified_at" | sed "s/'/''/g")',
    $message_count,
    '$(echo "$tags" | sed "s/'/''/g")',
    '$(echo "$keywords" | sed "s/'/''/g")',
    '$(echo "$source" | sed "s/'/''/g")',
    '$now'
)
ON CONFLICT(session_id) DO UPDATE SET
    project_path  = CASE WHEN $path_wins THEN excluded.project_path  ELSE sessions.project_path  END,
    project_name  = CASE WHEN $path_wins THEN excluded.project_name  ELSE sessions.project_name  END,
    summary       = CASE WHEN excluded.summary != '' AND ($wins OR sessions.summary = '') THEN excluded.summary ELSE sessions.summary END,
    first_prompt  = CASE WHEN excluded.first_prompt != '' AND ($wins OR sessions.first_prompt = '') THEN excluded.first_prompt ELSE sessions.first_prompt END,
    context_text  = CASE WHEN excluded.context_text != '' AND ($wins OR sessions.context_text = '') THEN excluded.context_text ELSE sessions.context_text END,
    assistant_text = CASE WHEN excluded.assistant_text != '' AND ($wins OR sessions.assistant_text = '') THEN excluded.assistant_text ELSE sessions.assistant_text END,
    files_changed  = CASE WHEN excluded.files_changed != '' AND ($wins OR sessions.files_changed = '') THEN excluded.files_changed ELSE sessions.files_changed END,
    commands_run   = CASE WHEN excluded.commands_run != '' AND ($wins OR sessions.commands_run = '') THEN excluded.commands_run ELSE sessions.commands_run END,
    search_aliases = CASE WHEN excluded.search_aliases != '' AND ($wins OR sessions.search_aliases = '') THEN excluded.search_aliases ELSE sessions.search_aliases END,
    git_branch    = CASE WHEN excluded.git_branch != '' THEN excluded.git_branch ELSE sessions.git_branch END,
    modified_at   = CASE WHEN excluded.modified_at > sessions.modified_at THEN excluded.modified_at ELSE sessions.modified_at END,
    message_count = CASE WHEN excluded.message_count > sessions.message_count THEN excluded.message_count ELSE sessions.message_count END,
    tags          = CASE WHEN excluded.tags != '' THEN excluded.tags ELSE sessions.tags END,
    keywords      = CASE WHEN excluded.keywords != '' THEN excluded.keywords ELSE sessions.keywords END,
    source        = CASE WHEN ($wins AND ($path_wins OR $same_kind)) OR ($path_wins AND NOT ($same_kind)) THEN excluded.source ELSE sessions.source END,
    indexed_at    = '$now';
SQL
}

session_index_upsert() {
    session_index_sql "$(_session_index_upsert_sql "$@")"
}

# ─── Upsert + FTS sync (for single-row operations like hooks) ───

session_index_upsert_with_fts() {
    local session_id="$1"
    local sid_escaped
    sid_escaped=$(echo "$session_id" | sed "s/'/''/g")

    # The row and its FTS entry in one sqlite3 call and one transaction: a failure part way exits
    # before COMMIT, the connection closes and the row change rolls back with it, so the two never
    # disagree. IMMEDIATE takes the write lock up front, where the busy timeout applies.
    session_index_sql "BEGIN IMMEDIATE;
$(_session_index_upsert_sql "$@")
DELETE FROM sessions_fts WHERE session_id = '$sid_escaped';
INSERT INTO sessions_fts (session_id, summary, first_prompt, tags, keywords, project_name, context_text, assistant_text, files_changed, commands_run, search_aliases)
    SELECT session_id, summary, first_prompt, tags, keywords, project_name, context_text, assistant_text, files_changed, commands_run, search_aliases
    FROM sessions WHERE session_id = '$sid_escaped';
COMMIT;"
}

# ─── Keyword Extraction ───────────────────────────────────

session_index_extract_keywords() {
    local text="$1"
    # Extract: kebab-case, dotted names, file extensions, underscored names
    # Note: grep -oE returns exit 1 on no match; || true prevents pipefail abort
    local regex_keywords
    regex_keywords=$(echo "$text" | tr '[:upper:]' '[:lower:]' | \
        (grep -oE '[a-z]+[-][a-z]+[-a-z]*|[a-z]+\.[a-z]+(\.[a-z]+)*|[a-z_]+\.(ts|tsx|js|jsx|py|sh|sql|json|md)|[a-z]+_[a-z_]+' || true) | \
        sort -u | tr '\n' ',' | sed 's/,$//')

    # YAKE key phrase extraction (optional — silently skipped if not installed)
    local yake_keywords
    # From / so the caller's working directory is not first on sys.path (a json.py or yake.py
    # there would be imported). Not -I: yake may live in the user site, which -I drops.
    yake_keywords=$(cd / && python3 -c "
import sys, os
deps = os.environ.get('SESSION_SEARCH_PYTHON_DEPS', '')
if deps and os.path.isdir(deps):
    sys.path.insert(0, deps)
try:
    import yake
    extractor = yake.KeywordExtractor(top=10, stopwords='en', dedupLim=0.7)
    text = sys.argv[1][:5000]
    keyphrases = extractor.extract_keywords(text)
    phrases = [kw[0].lower().replace(' ', '-') for kw in keyphrases if kw[1] < 0.1]
    print(','.join(phrases))
except ImportError:
    pass
except Exception:
    pass
" "$text" 2>/dev/null || true)

    # Merge and deduplicate
    local merged
    if [ -n "$regex_keywords" ] && [ -n "$yake_keywords" ]; then
        merged="$regex_keywords,$yake_keywords"
    elif [ -n "$regex_keywords" ]; then
        merged="$regex_keywords"
    else
        merged="$yake_keywords"
    fi

    # Deduplicate comma-separated list, output space-separated
    echo "$merged" | tr ',' '\n' | sort -u | tr '\n' ' '
}

# ─── Project Name from Path ───────────────────────────────

session_index_project_name() {
    local project_path="$1"
    basename "$project_path"
}

# ─── Lookup sessions-index.json ───────────────────────────
# Output: six lines, one field each: summary, firstPrompt, gitBranch, created, modified,
# messageCount. A line break inside a field becomes a space. Lines, not tabs: `IFS=$'\t' read`
# collapses an empty field (tab is IFS whitespace) and a tab inside a field shifts the rest.
# Read it with one `IFS= read -r` per field.

session_index_lookup_sessions_index() {
    local project_dir="$1"
    local session_id="$2"
    local index_file="$project_dir/sessions-index.json"

    if [ ! -f "$index_file" ]; then
        return 1
    fi

    jq -r --arg sid "$session_id" '
        first(.entries[] | select(.sessionId == $sid)) |
        (.summary // "", .firstPrompt // "", .gitBranch // "",
         .created // "", .modified // "", (.messageCount // 0)) |
        tostring | gsub("[\\r\\n]"; " ")
    ' "$index_file" 2>/dev/null
}

# ─── Extract Context Text from Transcript ─────────────────

session_index_extract_context() {
    local transcript_path="$1"
    local max_messages="${2:-10}"
    [ -f "$transcript_path" ] || return
    # -I (here and below): stdlib only, so isolated mode keeps the working directory, the user
    # site and PYTHON* variables off sys.path; a json.py where the hook runs is never imported.
    python3 -I -c "
import json, sys, re
msgs = []
total_user = 0
with open(sys.argv[1]) as f:
    for line in f:
        try:
            d = json.loads(line)
            if d.get('type') != 'user': continue
            total_user += 1
            content = d.get('message', {}).get('content', '')
            if isinstance(content, list):
                text = ' '.join(c.get('text','') for c in content if isinstance(c, dict) and c.get('type')=='text')
            else:
                text = str(content)
            text = text.strip()
            # Skip system/command/XML messages and single-word responses
            if not text or text.startswith('<') or text.startswith('<!--'): continue
            if len(text) < 10: continue
            # Skip plan preambles (## Context, ## Phase, markdown headers at start)
            # but keep the substantive parts
            lines = text.split('\n')
            substantive = []
            for ln in lines:
                ln = ln.strip()
                if not ln: continue
                # Skip markdown structure: headers, horizontal rules, code fences
                if re.match(r'^#{1,4}\s', ln) or ln.startswith('---') or ln.startswith('\`\`\`'): continue
                # Skip bullet points that are just labels
                if re.match(r'^[-*]\s\*\*\w+\*\*:', ln): continue
                substantive.append(ln)
            text = ' '.join(substantive)[:400]
            if len(text) < 10: continue
            msgs.append(text)
            if len(msgs) >= $max_messages: break
        except: pass
# Output: context text, then message count on a separate line
print(' '.join(msgs)[:2500])
print(total_user, file=sys.stderr)
" "$transcript_path" 2>/dev/null || echo ""
}

# Extract both context_text and message_count from a transcript
session_index_extract_transcript_meta() {
    local transcript_path="$1"
    [ -f "$transcript_path" ] || return
    python3 -I -c "
import json, sys
path = sys.argv[1]
user_count = 0
with open(path) as f:
    for line in f:
        try:
            d = json.loads(line)
            if d.get('type') == 'user':
                user_count += 1
        except: pass
print(user_count)
" "$transcript_path" 2>/dev/null || echo "0"
}

# ─── Extract Enriched Data from Transcript ─────────────────
# Extracts assistant text, file paths, and commands from transcript JSONL.
# Output: three lines, assistant_text, files_changed, commands_run, each flattened to one line.
# Lines, not tabs, for the reason above session_index_lookup_sessions_index: an empty
# assistant_text used to move files_changed into its column. Read it with one `IFS= read -r` each.

session_index_extract_enriched() {
    local transcript_path="$1"
    local max_assistant_chars="${2:-3000}"
    local max_files="${3:-100}"
    [ -f "$transcript_path" ] || { printf '\n\n'; return; }

    # Skip very large transcripts (>50MB) to prevent OOM
    local file_size
    file_size=$(stat -f%z "$transcript_path" 2>/dev/null || stat -c%s "$transcript_path" 2>/dev/null || echo 0)
    if [ "$file_size" -gt 52428800 ]; then
        session_index_log "Skipping large transcript ($file_size bytes): $transcript_path"
        printf '\n\n'
        return 0
    fi

    python3 -I -c "
import json, sys
try:
    assistant_texts = []
    files = set()
    commands = []
    line_count = 0
    max_lines = 10000
    with open(sys.argv[1]) as f:
        for line in f:
            line_count += 1
            if line_count > max_lines:
                break
            try:
                obj = json.loads(line)
                if obj.get('type') == 'assistant':
                    for block in obj.get('message', {}).get('content', []):
                        if block.get('type') == 'text':
                            text = block.get('text', '').strip()
                            if len(text) > 30 and not text.startswith('<'):
                                assistant_texts.append(text[:500])
                        elif block.get('type') == 'tool_use':
                            name = block.get('name', '')
                            inp = block.get('input', {})
                            if name in ('Read', 'Write', 'Edit'):
                                fp = inp.get('file_path', '')
                                if fp:
                                    files.add(fp)
                            elif name in ('Glob', 'Grep'):
                                path = inp.get('path', '')
                                pattern = inp.get('pattern', '')
                                if path: files.add(path)
                                if pattern: files.add(pattern)
                            elif name == 'Bash':
                                cmd = inp.get('command', '')
                                if cmd and len(cmd) < 500:
                                    commands.append(cmd)
                elif obj.get('type') == 'file-history-snapshot':
                    backups = obj.get('snapshot', {}).get('trackedFileBackups', {})
                    files.update(backups.keys())
            except:
                pass
    at = ' '.join(assistant_texts)[:$max_assistant_chars].replace('\t', ' ').replace('\n', ' ').replace('\r', ' ')
    fc = ' '.join(sorted(files)[:$max_files]).replace('\t', ' ').replace('\n', ' ').replace('\r', ' ')
    cr = ' '.join(commands[:50]).replace('\t', ' ').replace('\n', ' ').replace('\r', ' ')
    sys.stdout.write(at + '\n' + fc + '\n' + cr)
except MemoryError:
    sys.stdout.write('\n\n')
    sys.exit(0)
" "$transcript_path" 2>/dev/null || printf '\n\n'
}

# ─── Workflow result extraction ────────────────────────────
# A Dynamic Workflow writes its result to `<project>/<sid>/workflows/wf_*.json`, and nothing else
# records it: a finding that lived only there was invisible to claude-search.
# ONE python3 per changed file, printing TWO lines and nothing else:
#   line 1  first_prompt   `workflow <name>: <summary head>`, ≤500 chars
#   line 2  context_text   workflowName + summary + phase titles/details + every string in `result`
# Never `script` (the JS source) or `logs`. Newlines are the separator, not tabs, so an empty
# field cannot shift its neighbour (the TSV collapse). Prints nothing for a file it cannot read as
# a workflow object, which the caller treats as "track it, index nothing".
session_index_extract_workflow() {
    local wf_path="$1"
    local max_chars="${2:-${SESSION_INDEX_WF_MAX_CHARS:-32000}}"
    [ -f "$wf_path" ] || return 0

    local file_size
    file_size=$(stat -f%z "$wf_path" 2>/dev/null || stat -c%s "$wf_path" 2>/dev/null || echo 0)
    if [ "$file_size" -gt 52428800 ]; then
        session_index_log "Skipping large workflow file ($file_size bytes): $wf_path"
        return 0
    fi

    WF_PATH="$wf_path" WF_MAX_CHARS="$max_chars" python3 -I - <<'WF_PY' 2>/dev/null || true
import json
import os
import sys
from typing import Any


def flat(s: str) -> str:
    return " ".join(s.split())


def walk(node: Any, out: list[str], budget: list[int]) -> None:
    if budget[0] <= 0:
        return
    if isinstance(node, str):
        s = flat(node)
        if s:
            out.append(s)
            budget[0] -= len(s) + 1
    elif isinstance(node, dict):
        for v in node.values():
            walk(v, out, budget)
    elif isinstance(node, list):
        for v in node:
            walk(v, out, budget)


max_chars = int(os.environ["WF_MAX_CHARS"])
try:
    with open(os.environ["WF_PATH"], encoding="utf-8", errors="replace") as fh:
        d = json.load(fh)
except (OSError, ValueError, MemoryError):
    sys.exit(0)
if not isinstance(d, dict):
    sys.exit(0)

name = flat(str(d.get("workflowName") or ""))
summary = flat(str(d.get("summary") or ""))
parts: list[str] = [p for p in (name, summary) if p]
for ph in d.get("phases") or []:
    if isinstance(ph, dict):
        for k in ("title", "detail"):
            v = ph.get(k)
            if isinstance(v, str) and v.strip():
                parts.append(flat(v))
budget = [max_chars]
walk(d.get("result"), parts, budget)

head = f"workflow {name or '?'}: {summary}"[:500]
sys.stdout.write(head + "\n" + " ".join(parts)[:max_chars] + "\n")
WF_PY
}

# ─── Rebuild FTS (for bulk operations) ─────────────────────

session_index_rebuild_fts() {
    # One transaction: a failed INSERT closes the connection, which rolls back the DELETE, so the old
    # index stays. IMMEDIATE takes the write lock up front, where the busy timeout applies.
    session_index_sql <<'SQL'
BEGIN IMMEDIATE;
DELETE FROM sessions_fts;
INSERT INTO sessions_fts (session_id, summary, first_prompt, tags, keywords, project_name, context_text, assistant_text, files_changed, commands_run, search_aliases)
    SELECT session_id, summary, first_prompt, tags, keywords, project_name, context_text, assistant_text, files_changed, commands_run, search_aliases FROM sessions;
COMMIT;
SQL
}

# ─── Load Synonyms from JSON ──────────────────────────────

session_index_load_synonyms() {
    local synonyms_file="$1"
    if [ ! -f "$synonyms_file" ]; then
        session_index_log "Synonyms file not found: $synonyms_file"
        return 1
    fi

    jq -r '.[] | .term as $term | .category as $cat | .expansions[] | [$term, ., $cat] | @tsv' "$synonyms_file" | \
    while IFS=$'\t' read -r term expansion category; do
        # The exit carries a failed row out of this pipeline's subshell even where errexit is off.
        session_index_sql "INSERT OR IGNORE INTO synonyms (term, expansion, category) VALUES ('$(echo "$term" | sed "s/'/''/g")', '$(echo "$expansion" | sed "s/'/''/g")', '$(echo "$category" | sed "s/'/''/g")');" || exit $?
    done
}

# ─── File Tracking for Sweep Daemon ──────────────────────
# Creates file_tracking table and adds sweep columns to sessions.
# Idempotent — safe to call multiple times.

session_index_init_tracking() {
    [ -f "$SESSION_INDEX_DB" ] || return 0

    session_index_sql <<'SQL'
CREATE TABLE IF NOT EXISTS file_tracking (
    file_path     TEXT PRIMARY KEY,
    session_id    TEXT NOT NULL,
    project_dir   TEXT NOT NULL,
    last_mtime    INTEGER NOT NULL,
    last_size     INTEGER NOT NULL,
    last_swept_at TEXT NOT NULL,
    sweep_count   INTEGER DEFAULT 1,
    is_active     INTEGER DEFAULT 1
);
CREATE INDEX IF NOT EXISTS idx_tracking_session ON file_tracking(session_id);
SQL

    # Add sweep_mtime and sweep_size to sessions if missing
    local has_sweep_mtime
    has_sweep_mtime=$(session_index_sql "PRAGMA table_info(sessions);" 2>/dev/null | grep -c 'sweep_mtime' || true)
    if [ "$has_sweep_mtime" = "0" ]; then
        session_index_sql "ALTER TABLE sessions ADD COLUMN sweep_mtime INTEGER DEFAULT NULL;"
        session_index_sql "ALTER TABLE sessions ADD COLUMN sweep_size INTEGER DEFAULT NULL;"
        session_index_log "Migrated: added sweep_mtime, sweep_size columns to sessions"
    fi
}
