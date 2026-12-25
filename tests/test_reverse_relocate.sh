#!/usr/bin/env bash
#
# Tests for reverse.sh and relocator.sh --reverse.
# Pure bash mocks (psql, docker, curl, core.sh). No live Immich/Postgres/Docker.
# Every test runs in its own mktemp dir.

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"

PASS=0
FAIL=0

ok()  { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }

assert_eq() {
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected [$2], got [$3])"; fi
}
assert_file()    { if [[ -e "$2" ]]; then ok "$1"; else bad "$1 (missing: $2)"; fi; }
assert_no_file() { if [[ ! -e "$2" ]]; then ok "$1"; else bad "$1 (unexpected: $2)"; fi; }
assert_log()     { if grep -qF -- "$2" "$3" 2>/dev/null; then ok "$1"; else bad "$1 (not found in $3: $2)"; fi; }
assert_no_log()  { if ! grep -qF -- "$2" "$3" 2>/dev/null; then ok "$1"; else bad "$1 (unexpected in $3: $2)"; fi; }
assert_contains() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1 (output missing: $2)" ;; esac; }

summary_val() {
  printf '%s\n' "$out" | sed -n "s/.*$1: *\([0-9][0-9]*\).*/\1/p" | head -n 1
}

LIB_SINGLE="aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
LIB_U1="bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
LIB_U2="cccccccc-cccc-cccc-cccc-cccccccccccc"
LIB_SHARED="dddddddd-dddd-dddd-dddd-dddddddddddd"
OWNER1="eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
OWNER2="ffffffff-ffff-ffff-ffff-ffffffffffff"
OWNER_SHARED_UUID="99999999-9999-9999-9999-999999999999"

write_mocks() {
  cat > "$MOCK_BIN/psql" <<'MOCK_EOF'
#!/usr/bin/env bash
state="${MOCK_STATE_DIR:?MOCK_STATE_DIR not set}"
v_lib_name=""; v_lib_ids=""; v_orig_path=""; v_new_path=""; v_lib_id=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -v)
      k="${2%%=*}"
      val="${2#*=}"
      case "$k" in
        lib_name)  v_lib_name="$val" ;;
        lib_ids)   v_lib_ids="$val" ;;
        orig_path) v_orig_path="$val" ;;
        new_path)  v_new_path="$val" ;;
        lib_id)    v_lib_id="$val" ;;
      esac
      shift 2
      ;;
    *) shift ;;
  esac
done
sql=$(cat)
{
  echo "=== call ==="
  printf '%s\n' "$sql"
  echo "vars: lib_name=$v_lib_name lib_ids=$v_lib_ids orig_path=$v_orig_path new_path=$v_new_path lib_id=$v_lib_id"
} >> "$state/psql_calls.log"

if [[ "$sql" == *"UPDATE asset"* ]]; then
  result=$(cat "$state/mock_update_result" 2>/dev/null || echo "1")
  if [[ "$result" == "ERROR" ]]; then
    echo "mock psql: simulated DB error" >&2
    exit 1
  fi
  printf '%s\n' "$result"
  exit 0
fi

if [[ "$sql" == *"FROM library WHERE name"* ]]; then
  if [[ -f "$state/mock_libraries.txt" ]]; then
    while IFS='|' read -r name uuid; do
      if [[ "$name" == "$v_lib_name" ]]; then
        printf '%s\n' "$uuid"
        exit 0
      fi
    done < "$state/mock_libraries.txt"
  fi
  exit 0
fi

is_count=0
if [[ "$sql" == *"SELECT COUNT(*) FROM asset"* ]]; then
  if [[ -f "$state/mock_count_error" ]]; then
    echo "mock psql: simulated count error" >&2
    exit 1
  fi
  is_count=1
elif [[ "$sql" != *'SELECT a."ownerId"'* ]]; then
  echo "mock psql: unrecognized query" >&2
  exit 1
fi

ids="${v_lib_ids#\{}"
ids="${ids%\}}"
count=0
if [[ -f "$state/mock_assets.txt" ]]; then
  while IFS='|' read -r m_owner m_lib m_isext m_deleted m_path; do
    [[ -z "$m_owner" ]] && continue
    [[ "$m_isext" == "TRUE" ]] || continue
    [[ "$m_deleted" == "NULL" ]] || continue
    found=0
    oldifs="$IFS"
    IFS=','
    for x in $ids; do
      if [[ "$x" == "$m_lib" ]]; then found=1; break; fi
    done
    IFS="$oldifs"
    [[ "$found" == "1" ]] || continue
    if [[ "$is_count" == "1" ]]; then
      count=$((count + 1))
    else
      printf '%s|%s|%s\n' "$m_owner" "$m_lib" "$m_path"
    fi
  done < "$state/mock_assets.txt"
fi
if [[ "$is_count" == "1" ]]; then
  printf '%s\n' "$count"
fi
exit 0
MOCK_EOF

  cat > "$MOCK_BIN/docker" <<'MOCK_EOF'
#!/usr/bin/env bash
state="${MOCK_STATE_DIR:?MOCK_STATE_DIR not set}"
echo "docker $*" >> "$state/docker_calls.log"
case "${1:-}" in
  compose)
    case "${2:-}" in
      ps)   echo "mockcontainerid"; exit 0 ;;
      stop) exit 0 ;;
      up)   exit 0 ;;
    esac
    ;;
  exec)
    echo "-- mock pg_dump output"
    echo "PostgreSQL database dump complete"
    exit 0
    ;;
esac
exit 0
MOCK_EOF

  cat > "$MOCK_BIN/curl" <<'MOCK_EOF'
#!/usr/bin/env bash
state="${MOCK_STATE_DIR:?MOCK_STATE_DIR not set}"
echo "curl $*" >> "$state/curl_calls.log"
exit 1
MOCK_EOF

  chmod +x "$MOCK_BIN/psql" "$MOCK_BIN/docker" "$MOCK_BIN/curl"
}

setup() {
  if [[ -n "${TEST_ROOT:-}" ]]; then rm -rf "$TEST_ROOT"; fi
  TEST_ROOT=$(mktemp -d)
  UPLOAD_MOUNT="$TEST_ROOT/upload"
  mkdir -p "$UPLOAD_MOUNT/library"
  SRC_LINK="$TEST_ROOT/src"
  ln -s "$UPLOAD_MOUNT" "$SRC_LINK"
  EXT_DIR="$TEST_ROOT/ext";       mkdir -p "$EXT_DIR"
  EXT1_DIR="$TEST_ROOT/ext1";     mkdir -p "$EXT1_DIR"
  EXT2_DIR="$TEST_ROOT/ext2";     mkdir -p "$EXT2_DIR"
  EXTSHARED_DIR="$TEST_ROOT/extshared"; mkdir -p "$EXTSHARED_DIR"
  SCRIPT_DIR="$TEST_ROOT/scripts"
  mkdir -p "$SCRIPT_DIR"
  cp "$REPO_DIR/reverse.sh" "$SCRIPT_DIR/reverse.sh"
  MOCK_BIN="$TEST_ROOT/bin"
  mkdir -p "$MOCK_BIN"
  write_mocks
  MOCK_STATE_DIR="$TEST_ROOT/state"
  mkdir -p "$MOCK_STATE_DIR"
  COMPOSE_DIR="$TEST_ROOT/compose"
  mkdir -p "$COMPOSE_DIR"
}

teardown() {
  if [[ -n "${TEST_ROOT:-}" ]]; then rm -rf "$TEST_ROOT"; fi
  TEST_ROOT=""
}

write_single_env() {
  local api_key="${1:-}"
  local src="${2:-$SRC_LINK}"
  cat > "$SCRIPT_DIR/.env" <<EOF
SRC_DIR="$src"
UPLOAD_MOUNT="$UPLOAD_MOUNT"
EXTERNAL_LIBRARIES_COUNT=1
SINGLE_LIB_NAME="My Library"
SINGLE_DEST="$EXT_DIR"
OWNER_SHARED="00000000-0000-0000-0000-000000000000"
PGDATABASE="immich"
PGUSER="postgres"
PGPORT="5432"
PGPASSWORD="secret"
POSTGRES_CONTAINER="immich_postgres"
COMPOSE_DIR="$COMPOSE_DIR"
BACKUP_RETENTION_COUNT=5
IMMICH_API_KEY="$api_key"
EOF
}

write_multi_env() {
  local api_key="${1:-}"
  cat > "$SCRIPT_DIR/.env" <<EOF
SRC_DIR="$SRC_LINK"
UPLOAD_MOUNT="$UPLOAD_MOUNT"
EXTERNAL_LIBRARIES_COUNT=2
USER_1_LIB_NAME="User One Lib"
USER_1_DEST="$EXT1_DIR/"
USER_1_LABEL="user1"
USER_2_LIB_NAME="User Two Lib"
USER_2_DEST="$EXT2_DIR"
USER_2_LABEL="user2"
DEST_SHARED="$EXTSHARED_DIR"
LIBRARY_NAME_SHARED="Shared Lib"
OWNER_SHARED="$OWNER_SHARED_UUID"
PGDATABASE="immich"
PGUSER="postgres"
PGPORT="5432"
PGPASSWORD="secret"
POSTGRES_CONTAINER="immich_postgres"
COMPOSE_DIR="$COMPOSE_DIR"
BACKUP_RETENTION_COUNT=5
IMMICH_API_KEY="$api_key"
EOF
}

add_library() { printf '%s|%s\n' "$1" "$2" >> "$MOCK_STATE_DIR/mock_libraries.txt"; }
add_asset()   { printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5" >> "$MOCK_STATE_DIR/mock_assets.txt"; }

run_reverse() {
  out=$(PATH="$MOCK_BIN:$PATH" MOCK_STATE_DIR="$MOCK_STATE_DIR" "$SCRIPT_DIR/reverse.sh" "$@" 2>&1)
  rc=$?
}

setup_relocator() {
  cp "$REPO_DIR/relocator.sh" "$SCRIPT_DIR/relocator.sh"
  cat > "$SCRIPT_DIR/core.sh" <<'MOCK_EOF'
#!/usr/bin/env bash
state="${MOCK_STATE_DIR:?MOCK_STATE_DIR not set}"
echo "core.sh $*" >> "$state/core_calls.log"
case " $* " in
  *" --dry-run "*)
    c=$(cat "$state/mock_core_count" 2>/dev/null || echo "0")
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Files to relocate: $c"
    ;;
esac
exit 0
MOCK_EOF
  chmod +x "$SCRIPT_DIR/core.sh"
}

run_relocator() {
  out=$(PATH="$MOCK_BIN:$PATH" MOCK_STATE_DIR="$MOCK_STATE_DIR" "$SCRIPT_DIR/relocator.sh" "$@" 2>&1)
  rc=$?
}

echo "== reverse.sh =="

setup
out=$("$SCRIPT_DIR/reverse.sh" --help 2>&1); rc=$?
assert_eq "help exits 0 without .env" "0" "$rc"
assert_contains "help mentions --library" "--library" "$out"
teardown

setup
mkdir -p "$TEST_ROOT/notlink"
write_single_env "" "$TEST_ROOT/notlink"
add_library "My Library" "$LIB_SINGLE"
run_reverse --dry-run
assert_eq "missing symlink exits 1" "1" "$rc"
assert_contains "missing symlink error message" "Symlink" "$out"
teardown

setup
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/a.jpg"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/b.jpg"
add_asset "$OWNER1" "$LIB_SINGLE" "FALSE" "NULL" "$EXT_DIR/c.jpg"
run_reverse --dry-run
assert_eq "count dry-run exits 0" "0" "$rc"
assert_contains "count dry-run prints 2" "Files to relocate (reverse): 2" "$out"
teardown

setup
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/photo.jpg"
echo "data" > "$EXT_DIR/photo.jpg"
run_reverse --dry-run --full
assert_eq "full dry-run exits 0" "0" "$rc"
assert_contains "full dry-run planned move" "would move: $EXT_DIR/photo.jpg -> $SRC_LINK/library/photo.jpg" "$out"
assert_file "full dry-run keeps source" "$EXT_DIR/photo.jpg"
assert_no_file "full dry-run creates no dest" "$UPLOAD_MOUNT/library/photo.jpg"
teardown

setup
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/photo.jpg"
echo "data" > "$EXT_DIR/photo.jpg"
run_reverse
assert_eq "apply exits 0" "0" "$rc"
assert_no_file "apply removes source" "$EXT_DIR/photo.jpg"
assert_file "apply moves to internal library" "$UPLOAD_MOUNT/library/photo.jpg"
assert_file "external library dir not deleted" "$EXT_DIR"
assert_eq "apply moved counter" "1" "$(summary_val 'Moved + DB updated')"
assert_log "DB update sets isExternal=FALSE" '"isExternal"   = FALSE' "$MOCK_STATE_DIR/psql_calls.log"
assert_log "DB update sets libraryId=NULL" '"libraryId"    = NULL' "$MOCK_STATE_DIR/psql_calls.log"
assert_log "DB update new_path var" "new_path=$SRC_LINK/library/photo.jpg" "$MOCK_STATE_DIR/psql_calls.log"
set_clause=$(sed -n '/UPDATE asset a SET/,/WHERE a."originalPath"/p' "$MOCK_STATE_DIR/psql_calls.log")
case "$set_clause" in
  *ownerId*|*checksum*) bad "DB update preserves ownerId/checksum (SET clause touches them)" ;;
  *) ok "DB update preserves ownerId/checksum" ;;
esac
teardown

setup
write_multi_env
add_library "User One Lib" "$LIB_U1"
add_library "User Two Lib" "$LIB_U2"
add_library "Shared Lib" "$LIB_SHARED"
add_asset "$OWNER1" "$LIB_U1" "TRUE" "NULL" "$EXT1_DIR/p1.jpg"
add_asset "$OWNER_SHARED_UUID" "$LIB_SHARED" "TRUE" "NULL" "$EXTSHARED_DIR/s1.jpg"
echo "1" > "$EXT1_DIR/p1.jpg"
echo "2" > "$EXTSHARED_DIR/s1.jpg"
run_reverse
assert_eq "multi apply exits 0" "0" "$rc"
assert_file "user asset preserves relative path" "$UPLOAD_MOUNT/library/p1.jpg"
assert_file "shared asset preserves relative path" "$UPLOAD_MOUNT/library/s1.jpg"
assert_contains "shared warning logged" "ownerId stays as UserShared" "$out"
teardown

setup
write_multi_env
grep -v -E '^(DEST_SHARED|LIBRARY_NAME_SHARED|OWNER_SHARED)=' "$SCRIPT_DIR/.env" > "$SCRIPT_DIR/.env.no-shared"
printf '%s\n' 'OWNER_SHARED="00000000-0000-0000-0000-000000000000"' >> "$SCRIPT_DIR/.env.no-shared"
mv "$SCRIPT_DIR/.env.no-shared" "$SCRIPT_DIR/.env"
add_library "User One Lib" "$LIB_U1"
add_library "User Two Lib" "$LIB_U2"
run_reverse --dry-run
assert_eq "multi without shared exits 0" "0" "$rc"
assert_contains "multi without shared counts assets" "Files to relocate (reverse): 0" "$out"
teardown

setup
write_multi_env
add_library "User One Lib" "$LIB_U1"
add_library "User Two Lib" "$LIB_U2"
add_library "Shared Lib" "$LIB_SHARED"
add_asset "$OWNER1" "$LIB_U1" "TRUE" "NULL" "$EXT1_DIR/p1.jpg"
add_asset "$OWNER2" "$LIB_U2" "TRUE" "NULL" "$EXT2_DIR/p2.jpg"
run_reverse --dry-run
assert_contains "unfiltered count is 2" "Files to relocate (reverse): 2" "$out"
run_reverse --dry-run --library "User One Lib"
assert_eq "filtered dry-run exits 0" "0" "$rc"
assert_contains "filtered count is 1" "Files to relocate (reverse): 1" "$out"
run_reverse --dry-run --library "Nope"
assert_eq "unknown library exits 1" "1" "$rc"
assert_contains "unknown library error" "not found in configured external libraries" "$out"
teardown

setup
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/my photo|1.jpg"
echo "data" > "$EXT_DIR/my photo|1.jpg"
run_reverse
assert_eq "pipe filename exits 0" "0" "$rc"
assert_file "pipe filename moved intact" "$UPLOAD_MOUNT/library/my photo|1.jpg"
assert_log "pipe filename DB orig_path" "orig_path=$EXT_DIR/my photo|1.jpg" "$MOCK_STATE_DIR/psql_calls.log"
assert_log "pipe filename DB new_path" "new_path=$SRC_LINK/library/my photo|1.jpg" "$MOCK_STATE_DIR/psql_calls.log"
teardown

setup
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/../escape.jpg"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "/etc/passwd"
run_reverse
assert_eq "unsafe paths exit 0" "0" "$rc"
assert_eq "unsafe path counter is 2" "2" "$(summary_val 'Skipped (unsafe path)')"
assert_eq "nothing moved" "0" "$(summary_val 'Moved + DB updated')"
assert_no_file "no escape file created" "$TEST_ROOT/escape.jpg"
teardown

setup
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/photo.jpg"
echo "new" > "$EXT_DIR/photo.jpg"
mkdir -p "$UPLOAD_MOUNT/library/$OWNER1"
echo "original" > "$UPLOAD_MOUNT/library/photo.jpg"
run_reverse
assert_eq "dest-exists exits 0" "0" "$rc"
assert_eq "dest-exists counter is 1" "1" "$(summary_val 'Skipped (dest exists)')"
assert_file "source kept" "$EXT_DIR/photo.jpg"
assert_eq "dest not overwritten" "original" "$(cat "$UPLOAD_MOUNT/library/photo.jpg")"
teardown

setup
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/photo.jpg"
echo "data" > "$EXT_DIR/photo.jpg"
echo "ERROR" > "$MOCK_STATE_DIR/mock_update_result"
run_reverse
assert_eq "DB failure exits 1" "1" "$rc"
assert_file "DB failure restores source" "$EXT_DIR/photo.jpg"
assert_no_file "DB failure leaves no dest" "$UPLOAD_MOUNT/library/photo.jpg"
assert_eq "DB failure counter is 1" "1" "$(summary_val 'Failed')"
teardown

setup
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/photo.jpg"
echo "data" > "$EXT_DIR/photo.jpg"
echo "0" > "$MOCK_STATE_DIR/mock_update_result"
run_reverse
assert_eq "constraint conflict exits 0" "0" "$rc"
assert_file "constraint restores source" "$EXT_DIR/photo.jpg"
assert_eq "constraint counter is 1" "1" "$(summary_val 'Skipped (DB constraint)')"
assert_eq "constraint failed counter is 0" "0" "$(summary_val 'Failed')"
teardown

setup
write_single_env
add_library "My Library" "$LIB_SINGLE"
for n in 1 2 3; do
  add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/f$n.jpg"
  echo "data" > "$EXT_DIR/f$n.jpg"
done
run_reverse --limit 2
assert_eq "limit exits 0" "0" "$rc"
assert_eq "limit total seen is 2" "2" "$(summary_val 'Total files seen')"
assert_eq "limit moved is 2" "2" "$(summary_val 'Moved + DB updated')"
assert_no_file "limit moved f1" "$EXT_DIR/f1.jpg"
assert_no_file "limit moved f2" "$EXT_DIR/f2.jpg"
assert_file "limit leaves f3" "$EXT_DIR/f3.jpg"
teardown

setup
write_multi_env
add_library "User One Lib" "$LIB_U1"
add_library "User Two Lib" "$LIB_U2"
add_library "Shared Lib" "$LIB_SHARED"
add_asset "$OWNER1" "$LIB_U1" "TRUE" "NULL" "$EXT1_DIR/user1/2026/p1.jpg"
mkdir -p "$EXT1_DIR/user1/2026"
echo "data" > "$EXT1_DIR/user1/2026/p1.jpg"
run_reverse
assert_eq "multi forward-layout reverse exits 0" "0" "$rc"
assert_file "multi round-trip restores label path once" "$UPLOAD_MOUNT/library/user1/2026/p1.jpg"
assert_no_file "multi round-trip does not duplicate label" "$UPLOAD_MOUNT/library/user1/user1/2026/p1.jpg"
assert_log "multi round-trip DB path" "new_path=$SRC_LINK/library/user1/2026/p1.jpg" "$MOCK_STATE_DIR/psql_calls.log"
teardown

setup
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/2026/photo.jpg"
mkdir -p "$EXT_DIR/2026"
echo "data" > "$EXT_DIR/2026/photo.jpg"
run_reverse
assert_eq "single forward-layout reverse exits 0" "0" "$rc"
assert_file "single round-trip preserves relative path" "$UPLOAD_MOUNT/library/2026/photo.jpg"
assert_no_file "single round-trip does not prepend ownerId" "$UPLOAD_MOUNT/library/$OWNER1/2026/photo.jpg"
assert_log "single round-trip DB path" "new_path=$SRC_LINK/library/2026/photo.jpg" "$MOCK_STATE_DIR/psql_calls.log"
teardown

setup
write_multi_env
add_library "Shared Lib" "$LIB_SHARED"
add_asset "$OWNER_SHARED_UUID" "$LIB_SHARED" "TRUE" "NULL" "$EXTSHARED_DIR/user1/2026/s1.jpg"
mkdir -p "$EXTSHARED_DIR/user1/2026"
echo "data" > "$EXTSHARED_DIR/user1/2026/s1.jpg"
run_reverse --library "Shared Lib"
assert_eq "shared forward-layout reverse exits 0" "0" "$rc"
assert_file "shared round-trip preserves original relative path" "$UPLOAD_MOUNT/library/user1/2026/s1.jpg"
assert_no_file "shared round-trip does not prepend UserShared UUID" "$UPLOAD_MOUNT/library/$OWNER_SHARED_UUID/user1/2026/s1.jpg"
assert_contains "shared round-trip keeps owner warning" "ownerId stays as UserShared" "$out"
teardown

echo "== relocator.sh --reverse =="

setup
setup_relocator
write_single_env "dummy-api-key"
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/photo.jpg"
echo "data" > "$EXT_DIR/photo.jpg"
mkdir -p "$UPLOAD_MOUNT/library/emptydir"
run_relocator --reverse
assert_eq "relocator reverse exits 0" "0" "$rc"
assert_log "server stopped" "compose stop immich-server" "$MOCK_STATE_DIR/docker_calls.log"
assert_log "server restarted" "compose up -d immich-server" "$MOCK_STATE_DIR/docker_calls.log"
assert_log "db backup taken" "pg_dump" "$MOCK_STATE_DIR/docker_calls.log"
assert_file "backup file exists" "$(ls "$SCRIPT_DIR"/db-backups/immich_backup_*.sql 2>/dev/null | head -n 1)"
assert_no_file "STM job skipped (no curl calls)" "$MOCK_STATE_DIR/curl_calls.log"
assert_no_file "core.sh not called" "$MOCK_STATE_DIR/core_calls.log"
assert_file "file moved by reverse.sh" "$UPLOAD_MOUNT/library/photo.jpg"
assert_file "empty-dir delete skipped" "$UPLOAD_MOUNT/library/emptydir"
teardown

setup
setup_relocator
write_single_env
add_library "My Library" "$LIB_SINGLE"
run_relocator --reverse
assert_eq "0-file reverse exits 0" "0" "$rc"
assert_contains "0-file message" "No files to relocate (reverse)" "$out"
assert_no_log "0-file: no server stop" "stop immich-server" "$MOCK_STATE_DIR/docker_calls.log"
assert_no_log "0-file: no backup" "pg_dump" "$MOCK_STATE_DIR/docker_calls.log"
teardown

setup
setup_relocator
write_single_env
add_library "My Library" "$LIB_SINGLE"
touch "$MOCK_STATE_DIR/mock_count_error"
run_relocator --reverse
assert_eq "reverse count failure exits 1" "1" "$rc"
assert_contains "reverse count failure error" "Failed to count files for reverse relocation" "$out"
assert_no_log "count failure: no server stop" "stop immich-server" "$MOCK_STATE_DIR/docker_calls.log"
assert_no_log "count failure: no backup" "pg_dump" "$MOCK_STATE_DIR/docker_calls.log"
teardown

setup
setup_relocator
write_single_env
echo "7" > "$MOCK_STATE_DIR/mock_core_count"
run_relocator --dry-run
assert_eq "forward dry-run exits 0" "0" "$rc"
assert_log "core.sh invoked" "core.sh --dry-run" "$MOCK_STATE_DIR/core_calls.log"
assert_no_file "reverse.sh not invoked (no psql calls)" "$MOCK_STATE_DIR/psql_calls.log"
assert_contains "forward count shown" "Files to relocate: 7" "$out"
teardown

setup
setup_relocator
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/photo.jpg"
run_relocator --reverse --dry-run
assert_eq "reverse dry-run exits 0" "0" "$rc"
assert_contains "reverse count via relocator" "Files to relocate (reverse): 1" "$out"
assert_no_file "core.sh not called" "$MOCK_STATE_DIR/core_calls.log"
assert_no_file "no docker calls" "$MOCK_STATE_DIR/docker_calls.log"
teardown

setup
setup_relocator
write_single_env
add_library "My Library" "$LIB_SINGLE"
add_asset "$OWNER1" "$LIB_SINGLE" "TRUE" "NULL" "$EXT_DIR/photo.jpg"
echo "data" > "$EXT_DIR/photo.jpg"
run_relocator --reverse --dry-run --full
assert_eq "reverse full dry-run exits 0" "0" "$rc"
assert_contains "planned move via relocator" "would move: $EXT_DIR/photo.jpg -> $SRC_LINK/library/photo.jpg" "$out"
assert_file "no move in dry-run" "$EXT_DIR/photo.jpg"
teardown

setup
setup_relocator
write_single_env "dummy-api-key"
run_relocator --reverse --template-only
assert_eq "template-only plus reverse exits 1" "1" "$rc"
assert_contains "template-only plus reverse error" "--template-only cannot be combined with --reverse" "$out"
assert_no_file "template-only plus reverse: no curl calls" "$MOCK_STATE_DIR/curl_calls.log"
assert_no_file "template-only plus reverse: no docker calls" "$MOCK_STATE_DIR/docker_calls.log"
assert_no_file "template-only plus reverse: no core calls" "$MOCK_STATE_DIR/core_calls.log"
teardown

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
