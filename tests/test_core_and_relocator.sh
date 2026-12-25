#!/usr/bin/env bash
# Mock-only regression tests for core.sh, relocator.sh and the psql wrapper.

set -u -o pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORIGINAL_PATH="$PATH"
TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/immich-relocator-tests.XXXXXX")"
trap 'rm -rf "$TEST_TMP"' EXIT

PASSED=0
FAILED=0
TEST_NUMBER=0
CASE_DIR=""

fail() {
  printf 'ASSERT: %s
' "$*" >&2
  return 1
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local message="${3:-values differ}"
  if [[ "$actual" != "$expected" ]]; then
    printf 'ASSERT: %s (expected <%s>, got <%s>)
' "$message" "$expected" "$actual" >&2
    return 1
  fi
}

assert_contains() {
  local file="$1"
  local text="$2"
  if [[ ! -f "$file" ]] || ! grep -Fq -- "$text" "$file"; then
    printf 'ASSERT: %s does not contain: %s
' "$file" "$text" >&2
    return 1
  fi
}

assert_not_contains() {
  local file="$1"
  local text="$2"
  if [[ -f "$file" ]] && grep -Fq -- "$text" "$file"; then
    printf 'ASSERT: %s unexpectedly contains: %s
' "$file" "$text" >&2
    return 1
  fi
}

assert_exists() {
  [[ -e "$1" || -L "$1" ]] || fail "missing path: $1"
}

assert_not_exists() {
  [[ ! -e "$1" && ! -L "$1" ]] || fail "unexpected path: $1"
}

set_env() {
  local key="$1"
  local value="$2"
  local line
  local tmp="$CASE_DIR/.env.tmp"
  while IFS= read -r line; do
    if [[ "$line" == "$key="* ]]; then
      printf '%s=%q
' "$key" "$value"
    else
      printf '%s
' "$line"
    fi
  done < "$CASE_DIR/.env" > "$tmp"
  mv "$tmp" "$CASE_DIR/.env"
}

write_env() {
  cat > "$CASE_DIR/.env" <<EOF
PGDATABASE="immich"
PGUSER="postgres"
PGPORT="5432"
PGPASSWORD="test-password"
PGHOST=""
POSTGRES_CONTAINER="immich_postgres"
IMMICH_API_KEY=""
IMMICH_API_URL="http://immich.test"
COMPOSE_DIR="$CASE_DIR/compose"
UPLOAD_MOUNT="$CASE_DIR/upload"
SRC_DIR="$CASE_DIR/source/"
EXTERNAL_LIBRARIES_COUNT=1
SINGLE_LIB_NAME="Everyone Pictures"
SINGLE_DEST="$CASE_DIR/dest"
USER_1_LIB_NAME="User1 Pictures"
USER_1_DEST="$CASE_DIR/dest1"
USER_1_LABEL="alice"
USER_2_LIB_NAME="User2 Pictures"
USER_2_DEST="$CASE_DIR/dest2"
USER_2_LABEL="bob"
FOLDER_RESTRUCTURE=false
OWNER_SHARED="00000000-0000-0000-0000-000000000000"
DEST_SHARED="$CASE_DIR/shared"
LIBRARY_NAME_SHARED="Shared User Pictures"
BACKUP_RETENTION_COUNT=2
EOF
}

make_mocks() {
  cat > "$CASE_DIR/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -u
{
  printf 'CALL'
  printf ' %q' "$@"
  printf '
'
} >> "${MOCK_DOCKER_LOG:?}"
printf 'PGUSER=%s PGDATABASE=%s PGPORT=%s PGPASSWORD_SET=%s
'   "${PGUSER:-}" "${PGDATABASE:-}" "${PGPORT:-}" "${PGPASSWORD:+1}" >> "${MOCK_DOCKER_ENV_LOG:?}"

if [[ "${1:-}" == "compose" ]]; then
  case "${2:-}" in
    ps)
      if [[ "${MOCK_SERVER_RUNNING:-1}" == "1" ]]; then
        printf '%s
' "${MOCK_SERVER_ID:-controller}"
      fi
      ;;
    stop)
      : > "${MOCK_STATE_DIR:?}/stopped"
      ;;
    up)
      : > "${MOCK_STATE_DIR:?}/started"
      ;;
  esac
  exit 0
fi

if [[ "${1:-}" == "exec" ]]; then
  is_pg_dump=false
  for arg in "$@"; do
    [[ "$arg" == "pg_dump" ]] && is_pg_dump=true
  done
  if [[ "$is_pg_dump" == true ]]; then
    if [[ "${MOCK_PG_DUMP_FAIL:-0}" == "1" ]]; then
      printf '%s
' '-- partial dump'
      exit 1
    fi
    printf '%s
' '-- mock dump' '-- PostgreSQL database dump complete'
  fi
fi
exit 0
EOF

  cat > "$CASE_DIR/bin/psql" <<'EOF'
#!/usr/bin/env bash
set -u
sql=$(cat)
{
  printf 'CALL'
  printf ' %q' "$@"
  printf '
%s
END
' "$sql"
} >> "${MOCK_PSQL_LOG:?}"

if [[ "${MOCK_PSQL_FAIL:-}" == "count" && "$sql" == *"SELECT COUNT(*) FROM asset"* ]]; then
  exit 1
fi
if [[ "${MOCK_PSQL_FAIL:-}" == "bulk" && "$sql" == *'SELECT a."originalPath"'* ]]; then
  exit 1
fi

if [[ "$sql" == *"SELECT id FROM library"* ]]; then
  lib_name=""
  previous=""
  for arg in "$@"; do
    if [[ "$previous" == "-v" && "$arg" == lib_name=* ]]; then
      lib_name="${arg#lib_name=}"
    fi
    previous="$arg"
  done
  case "$lib_name" in
    "Everyone Pictures") printf '%s
' '11111111-1111-1111-1111-111111111111' ;;
    "User1 Pictures") printf '%s
' '22222222-2222-2222-2222-222222222222' ;;
    "User2 Pictures") printf '%s
' '33333333-3333-3333-3333-333333333333' ;;
    "Shared User Pictures") printf '%s
' 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' ;;
  esac
  exit 0
fi

if [[ "$sql" == *"SELECT COUNT(DISTINCT a.id)"* ]]; then
  printf '%s
' '0'
  exit 0
fi

if [[ "$sql" == *"WITH updated AS"* ]]; then
  case "${MOCK_UPDATE_BEHAVIOR:-one}" in
    fail) exit 1 ;;
    zero) printf '%s
' '0' ;;
    *) printf '%s
' '1' ;;
  esac
  exit 0
fi

if [[ "$sql" == *'SELECT a."originalPath"'* ]]; then
  if [[ -f "${MOCK_ROWS_FILE:-}" ]]; then
    cat "$MOCK_ROWS_FILE"
  fi
  exit 0
fi

if [[ "$sql" == *"SELECT COUNT(*) FROM asset"* ]]; then
  if [[ -n "${MOCK_COUNT:-}" ]]; then
    printf '%s
' "$MOCK_COUNT"
  elif [[ -f "${MOCK_ROWS_FILE:-}" ]]; then
    wc -l < "$MOCK_ROWS_FILE" | tr -d '[:space:]'
    printf '
'
  else
    printf '%s
' '0'
  fi
  exit 0
fi

printf '%s
' '0'
EOF

  cat > "$CASE_DIR/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -u
{
  printf 'CALL'
  printf ' %q' "$@"
  printf '
'
} >> "${MOCK_CURL_LOG:?}"
url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -X)
      shift
      ;;
    http://*|https://*)
      url="$1"
      ;;
  esac
  shift
done

if [[ "$url" == *"/api/jobs/"* ]]; then
  case "${MOCK_CURL_MODE:-success}" in
    start_network) exit 7 ;;
    401) printf '%s' '401'; exit 0 ;;
    *) printf '%s' '200'; exit 0 ;;
  esac
fi

if [[ "$url" == *"/api/queues/"* ]]; then
  case "${MOCK_CURL_MODE:-success}" in
    status_network) exit 7 ;;
    paused) printf '%s
' '{"active": 0, "waiting": 0, "isPaused": true}' ;;
    invalid) printf '%s
' 'not-json' ;;
    *) printf '%s
' '{"active": 0, "waiting": 0, "isPaused": false}' ;;
  esac
  exit 0
fi
exit 0
EOF

  cat > "$CASE_DIR/bin/sleep" <<'EOF'
#!/usr/bin/env bash
printf '%s
' "$*" >> "${MOCK_SLEEP_LOG:?}"
EOF

  chmod +x "$CASE_DIR/bin/docker" "$CASE_DIR/bin/psql" "$CASE_DIR/bin/curl" "$CASE_DIR/bin/sleep"
}

setup_case() {
  CASE_DIR=$(mktemp -d "$TEST_TMP/case.XXXXXX") || return 1
  mkdir -p "$CASE_DIR/bin" "$CASE_DIR/compose" "$CASE_DIR/upload/library" "$CASE_DIR/upload/upload" "$CASE_DIR/state" || return 1
  cp "$ROOT_DIR/core.sh" "$ROOT_DIR/relocator.sh" "$CASE_DIR/" || return 1
  make_mocks || return 1
  write_env || return 1
  ln -s "$CASE_DIR/upload" "$CASE_DIR/source" || return 1

  export MOCK_STATE_DIR="$CASE_DIR/state"
  export MOCK_DOCKER_LOG="$CASE_DIR/docker.log"
  export MOCK_DOCKER_ENV_LOG="$CASE_DIR/docker-env.log"
  export MOCK_PSQL_LOG="$CASE_DIR/psql.log"
  export MOCK_CURL_LOG="$CASE_DIR/curl.log"
  export MOCK_SLEEP_LOG="$CASE_DIR/sleep.log"
  export MOCK_ROWS_FILE="$CASE_DIR/rows"
  : > "$MOCK_ROWS_FILE"
}

run_core() {
  (cd "$CASE_DIR" && PATH="$CASE_DIR/bin:$ORIGINAL_PATH" "$CASE_DIR/core.sh" "$@")
}

run_relocator() {
  (cd "$CASE_DIR" && PATH="$CASE_DIR/bin:$ORIGINAL_PATH" "$CASE_DIR/relocator.sh" "$@")
}

make_source_file() {
  local relative="$1"
  local content="${2:-data}"
  mkdir -p "$CASE_DIR/upload/$(dirname "$relative")" || return 1
  printf '%s
' "$content" > "$CASE_DIR/upload/$relative"
}

run_test() {
  local name="$1"
  shift
  local log
  TEST_NUMBER=$((TEST_NUMBER + 1))
  log="$TEST_TMP/test-$TEST_NUMBER.log"
  if ( "$@" ) > "$log" 2>&1; then
    PASSED=$((PASSED + 1))
    printf 'PASS: %s
' "$name"
  else
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s
' "$name"
    sed 's/^/  /' "$log"
  fi
}

test_psql_wrapper() {
  setup_case || return 1
  cp "$ROOT_DIR/psql" "$CASE_DIR/psql" || return 1
  export PGUSER="alice" PGPASSWORD="super-secret" PGDATABASE="immich" PGPORT="5433" PGHOST="do-not-forward"
  export POSTGRES_CONTAINER="custom_pg"
  local output status
  output=$(cd "$CASE_DIR" && PATH="$CASE_DIR/bin:$ORIGINAL_PATH" "$CASE_DIR/psql" -At -c 'SELECT 1' 2>&1)
  status=$?
  assert_eq 0 "$status" "psql wrapper failed: $output" || return 1
  assert_contains "$MOCK_DOCKER_LOG" '-e PGUSER -e PGPASSWORD -e PGDATABASE -e PGPORT custom_pg psql' || return 1
  assert_not_contains "$MOCK_DOCKER_LOG" 'super-secret' || return 1
  assert_not_contains "$MOCK_DOCKER_LOG" 'PGHOST' || return 1
  assert_not_contains "$MOCK_DOCKER_LOG" 'PGUSER=alice' || return 1
  assert_contains "$MOCK_DOCKER_ENV_LOG" 'PGPASSWORD_SET=1' || return 1

  : > "$MOCK_DOCKER_LOG"
  unset POSTGRES_CONTAINER
  output=$(cd "$CASE_DIR" && PATH="$CASE_DIR/bin:$ORIGINAL_PATH" "$CASE_DIR/psql" -At 2>&1)
  status=$?
  assert_eq 0 "$status" "psql wrapper default failed: $output" || return 1
  assert_contains "$MOCK_DOCKER_LOG" 'immich_postgres psql' || return 1
}

test_core_help_without_env() {
  setup_case || return 1
  rm -f "$CASE_DIR/.env"
  local output status
  output=$(run_core --help 2>&1)
  status=$?
  assert_eq 0 "$status" "core --help failed: $output" || return 1
  [[ "$output" == *"--dry-run"* ]] || fail "help output missing options"
}

test_core_rejects_external_count() {
  setup_case || return 1
  local value output status
  for value in 0 abc; do
    set_env EXTERNAL_LIBRARIES_COUNT "$value" || return 1
    output=$(run_core --dry-run 2>&1)
    status=$?
    [[ $status -ne 0 ]] || fail "EXTERNAL_LIBRARIES_COUNT=$value was accepted"
    [[ "$output" == *"EXTERNAL_LIBRARIES_COUNT"* ]] || fail "missing validation error for $value"
  done
}

test_core_rejects_limit() {
  setup_case || return 1
  local value output status
  for value in 0 -1 abc; do
    output=$(run_core --dry-run --limit "$value" 2>&1)
    status=$?
    [[ $status -ne 0 ]] || fail "--limit $value was accepted"
    [[ "$output" == *"--limit requires a positive integer"* ]] || fail "missing limit error for $value"
  done
}

test_core_rejects_owner_uuid() {
  setup_case || return 1
  set_env EXTERNAL_LIBRARIES_COUNT 2 || return 1
  set_env OWNER_SHARED 'not-a-uuid' || return 1
  local output status
  output=$(run_core --dry-run 2>&1)
  status=$?
  [[ $status -ne 0 ]] || fail "invalid OWNER_SHARED was accepted"
  [[ "$output" == *"OWNER_SHARED"* ]] || fail "missing OWNER_SHARED validation error"
}

test_core_rejects_missing_symlink() {
  setup_case || return 1
  rm -f "$CASE_DIR/source"
  local output status
  output=$(run_core --dry-run 2>&1)
  status=$?
  [[ $status -ne 0 ]] || fail "missing symlink was accepted"
  [[ "$output" == *"Symlink"* ]] || fail "missing symlink error"
}

test_core_normalizes_src_dir() {
  setup_case || return 1
  set_env SRC_DIR "$CASE_DIR/source" || return 1
  make_source_file 'library/2026/photo.jpg' || return 1
  printf '%s
' "$CASE_DIR/source/library/2026/photo.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core --dry-run --full --verbose 2>&1)
  status=$?
  assert_eq 0 "$status" "normalized SRC_DIR run failed: $output" || return 1
  [[ "$output" == *"Source:      $CASE_DIR/source/"* ]] || fail "SRC_DIR was not normalized"
  [[ "$output" == *"$CASE_DIR/dest/2026/photo.jpg"* ]] || fail "destination path is wrong: $output"
  [[ "$output" != *"$CASE_DIR/dest//library"* ]] || fail "double slash or library prefix leaked into destination"
  assert_contains "$MOCK_PSQL_LOG" "src_prefix=$CASE_DIR/source/" || return 1
}

test_core_count_dry_run_filters_paths() {
  setup_case || return 1
  export MOCK_COUNT=2
  local output status
  output=$(run_core --dry-run 2>&1)
  status=$?
  assert_eq 0 "$status" "count dry-run failed: $output" || return 1
  [[ "$output" == *"Files to relocate: 2"* ]] || fail "count missing from output"
  assert_contains "$MOCK_PSQL_LOG" "starts_with(a.\"originalPath\", :'src_prefix' || 'library/')" || return 1
  assert_contains "$MOCK_PSQL_LOG" "starts_with(a.\"originalPath\", :'src_prefix' || 'upload/')" || return 1
  assert_not_contains "$MOCK_PSQL_LOG" "LIKE :'src_prefix'" || return 1
  assert_not_exists "$CASE_DIR/dest"
}

test_core_full_dry_run_and_footer() {
  setup_case || return 1
  make_source_file 'library/2026/photo.jpg' || return 1
  printf '%s
'     "$CASE_DIR/source/library/2026/photo.jpg|personal"     "$CASE_DIR/source/library/2026/missing.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core --dry-run --full 2>&1)
  status=$?
  assert_eq 0 "$status" "full dry-run failed: $output" || return 1
  [[ "$output" == *"Would move (dry-run):     1"* ]] || fail "wrong dry-run move count"
  [[ "$output" == *"Skipped (not on disk):    1"* ]] || fail "wrong missing-file count"
  [[ "$output" == *"DRY-RUN: no changes made. Run without --dry-run to apply."* ]] || fail "dry-run footer is wrong"
  assert_not_contains "$MOCK_PSQL_LOG" 'WITH updated AS' || return 1
  assert_not_exists "$CASE_DIR/dest"
}

test_core_single_apply() {
  setup_case || return 1
  make_source_file 'library/2026/photo.jpg' 'original-content' || return 1
  printf '%s
' "$CASE_DIR/source/library/2026/photo.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core 2>&1)
  status=$?
  assert_eq 0 "$status" "single apply failed: $output" || return 1
  assert_not_exists "$CASE_DIR/source/library/2026/photo.jpg" || return 1
  assert_exists "$CASE_DIR/dest/2026/photo.jpg" || return 1
  assert_contains "$CASE_DIR/dest/2026/photo.jpg" 'original-content' || return 1
  assert_contains "$MOCK_PSQL_LOG" 'WITH updated AS' || return 1
  assert_contains "$MOCK_PSQL_LOG" "orig_path=$CASE_DIR/source/library/2026/photo.jpg" || return 1
  assert_contains "$MOCK_PSQL_LOG" "new_path=$CASE_DIR/dest/2026/photo.jpg" || return 1
  assert_contains "$MOCK_PSQL_LOG" 'lib_id=11111111-1111-1111-1111-111111111111' || return 1
  assert_contains "$MOCK_PSQL_LOG" 'set_owner=false' || return 1
}

test_core_skips_existing_and_missing() {
  setup_case || return 1
  make_source_file 'library/2026/existing.jpg' 'source-content' || return 1
  mkdir -p "$CASE_DIR/dest/2026" || return 1
  printf '%s
' 'dest-content' > "$CASE_DIR/dest/2026/existing.jpg"
  printf '%s
'     "$CASE_DIR/source/library/2026/existing.jpg|personal"     "$CASE_DIR/source/library/2026/missing.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core 2>&1)
  status=$?
  assert_eq 0 "$status" "skip run failed: $output" || return 1
  assert_exists "$CASE_DIR/source/library/2026/existing.jpg" || return 1
  assert_contains "$CASE_DIR/dest/2026/existing.jpg" 'dest-content' || return 1
  [[ "$output" == *"Skipped (dest exists):    1"* ]] || fail "destination skip not counted"
  [[ "$output" == *"Skipped (not on disk):    1"* ]] || fail "missing file skip not counted"
  assert_not_contains "$MOCK_PSQL_LOG" 'WITH updated AS' || return 1
}

test_core_multi_routing_and_anchored_labels() {
  setup_case || return 1
  set_env EXTERNAL_LIBRARIES_COUNT 2 || return 1
  make_source_file 'library/alice/2026/one.jpg' || return 1
  make_source_file 'library/bob/2026/album/library/alice/two.jpg' || return 1
  printf '%s
'     "$CASE_DIR/source/library/alice/2026/one.jpg|personal"     "$CASE_DIR/source/library/bob/2026/album/library/alice/two.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core 2>&1)
  status=$?
  assert_eq 0 "$status" "multi-library apply failed: $output" || return 1
  assert_exists "$CASE_DIR/dest1/alice/2026/one.jpg" || return 1
  assert_exists "$CASE_DIR/dest2/bob/2026/album/library/alice/two.jpg" || return 1
  assert_not_exists "$CASE_DIR/dest1/bob/2026/album/library/alice/two.jpg"
}

test_core_user_shared_routing() {
  setup_case || return 1
  set_env EXTERNAL_LIBRARIES_COUNT 2 || return 1
  set_env OWNER_SHARED 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' || return 1
  make_source_file 'library/alice/2026/shared.jpg' || return 1
  printf '%s
' "$CASE_DIR/source/library/alice/2026/shared.jpg|shared" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core 2>&1)
  status=$?
  assert_eq 0 "$status" "UserShared apply failed: $output" || return 1
  assert_exists "$CASE_DIR/shared/alice/2026/shared.jpg" || return 1
  assert_contains "$MOCK_PSQL_LOG" 'lib_id=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' || return 1
  assert_contains "$MOCK_PSQL_LOG" 'owner_id=bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' || return 1
  assert_contains "$MOCK_PSQL_LOG" 'set_owner=true' || return 1
}

test_core_folder_restructure() {
  setup_case || return 1
  set_env EXTERNAL_LIBRARIES_COUNT 2 || return 1
  set_env IMMICH_API_KEY 'key' || return 1
  set_env FOLDER_RESTRUCTURE true || return 1
  make_source_file 'library/alice/2026/Trip/Camera/photo.jpg' || return 1
  printf '%s
' "$CASE_DIR/source/library/alice/2026/Trip/Camera/photo.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core 2>&1)
  status=$?
  assert_eq 0 "$status" "folder restructure failed: $output" || return 1
  assert_exists "$CASE_DIR/dest1/Trip/alice/Camera/photo.jpg"
}

test_core_rename_sed_escapes_labels() {
  setup_case || return 1
  local label='a&b|c]de'
  set_env EXTERNAL_LIBRARIES_COUNT 2 || return 1
  set_env IMMICH_API_KEY 'key' || return 1
  set_env FOLDER_RESTRUCTURE true || return 1
  set_env USER_1_LABEL "$label" || return 1
  make_source_file "library/$label/2026/Trip/photo.jpg" || return 1
  printf '%s
' "$CASE_DIR/source/library/$label/2026/Trip/photo.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core 2>&1)
  status=$?
  assert_eq 0 "$status" "special-label restructure failed: $output" || return 1
  assert_exists "$CASE_DIR/dest1/Trip/$label/photo.jpg" || return 1
  [[ "$output" != *"WARN: No files match expected path pattern"* ]] || fail "special label triggered path warning"
}

test_core_spaces_pipes_and_sql_wildcards() {
  setup_case || return 1
  local src="$CASE_DIR/source_%_"
  ln -s "$CASE_DIR/upload" "$src" || return 1
  set_env SRC_DIR "$src" || return 1
  make_source_file 'library/2026/a b|c.jpg' 'pipe-content' || return 1
  printf '%s
' "$src/library/2026/a b|c.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core 2>&1)
  status=$?
  assert_eq 0 "$status" "special filename run failed: $output" || return 1
  assert_exists "$CASE_DIR/dest/2026/a b|c.jpg" || return 1
  assert_not_exists "$src/library/2026/a b|c.jpg" || return 1
  assert_contains "$MOCK_PSQL_LOG" "starts_with(a.\"originalPath\", :'src_prefix' || 'library/')" || return 1
  assert_not_contains "$MOCK_PSQL_LOG" "LIKE :'src_prefix'" || return 1
}

test_core_limit_inside_loop() {
  setup_case || return 1
  make_source_file 'library/2026/photo.jpg' || return 1
  local i
  : > "$MOCK_ROWS_FILE"
  for ((i = 0; i < 2000; i++)); do
    printf '%s
' "$CASE_DIR/source/library/2026/photo.jpg|personal" >> "$MOCK_ROWS_FILE"
  done
  local output status
  output=$(run_core --dry-run --full --limit 2 2>&1)
  status=$?
  assert_eq 0 "$status" "limit run failed: $output" || return 1
  [[ "$output" == *"Total files seen:         2"* ]] || fail "limit did not process exactly two rows"
  [[ "$output" == *"Would move (dry-run):     2"* ]] || fail "limit move count is wrong"
}

test_core_db_failure_restores_and_exits() {
  setup_case || return 1
  export MOCK_UPDATE_BEHAVIOR=fail
  make_source_file 'library/2026/photo.jpg' 'restore-content' || return 1
  printf '%s
' "$CASE_DIR/source/library/2026/photo.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core 2>&1)
  status=$?
  [[ $status -ne 0 ]] || fail "DB failure returned zero"
  [[ "$output" == *"FAIL DB (restoring): photo.jpg"* ]] || fail "DB failure was not logged"
  [[ "$output" == *"Failed:                   1"* ]] || fail "DB failure counter is wrong"
  assert_exists "$CASE_DIR/source/library/2026/photo.jpg" || return 1
  assert_contains "$CASE_DIR/source/library/2026/photo.jpg" 'restore-content' || return 1
  assert_not_exists "$CASE_DIR/dest/2026/photo.jpg"
}

test_core_constraint_conflict_restores() {
  setup_case || return 1
  export MOCK_UPDATE_BEHAVIOR=zero
  make_source_file 'library/2026/photo.jpg' 'restore-content' || return 1
  printf '%s
' "$CASE_DIR/source/library/2026/photo.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_core 2>&1)
  status=$?
  assert_eq 0 "$status" "constraint conflict run failed: $output" || return 1
  [[ "$output" == *"Skipped (DB constraint):  1"* ]] || fail "constraint counter is wrong"
  [[ "$output" == *"Failed:                   0"* ]] || fail "constraint conflict marked as failed"
  assert_exists "$CASE_DIR/source/library/2026/photo.jpg" || return 1
  assert_not_exists "$CASE_DIR/dest/2026/photo.jpg"
}

test_core_live_lock_blocks() {
  setup_case || return 1
  printf '%s
' "$$" > "$CASE_DIR/.lock"
  local output status
  output=$(run_core --dry-run 2>&1)
  status=$?
  [[ $status -ne 0 ]] || fail "live lock did not block core"
  [[ "$output" == *"another instance is running"* ]] || fail "live lock error missing"
}

test_core_stale_lock_cleaned() {
  setup_case || return 1
  printf '%s
' '99999999' > "$CASE_DIR/.lock"
  local output status
  output=$(run_core --dry-run 2>&1)
  status=$?
  assert_eq 0 "$status" "stale lock run failed: $output" || return 1
  assert_not_exists "$CASE_DIR/.lock"
}

test_relocator_help_without_env() {
  setup_case || return 1
  rm -f "$CASE_DIR/.env"
  local output status
  output=$(run_relocator --help 2>&1)
  status=$?
  assert_eq 0 "$status" "relocator --help failed: $output" || return 1
  [[ "$output" == *"--dry-run"* ]] || fail "relocator help did not delegate to core"
  assert_not_exists "$MOCK_DOCKER_LOG"
}

test_relocator_rejects_retention() {
  setup_case || return 1
  local value output status
  for value in 0 abc; do
    set_env BACKUP_RETENTION_COUNT "$value" || return 1
    output=$(run_relocator --dry-run 2>&1)
    status=$?
    [[ $status -ne 0 ]] || fail "BACKUP_RETENTION_COUNT=$value was accepted"
    [[ "$output" == *"BACKUP_RETENTION_COUNT"* ]] || fail "missing retention validation error"
  done
}

test_relocator_count_only_avoids_docker() {
  setup_case || return 1
  export MOCK_COUNT=2
  local output status
  output=$(run_relocator --dry-run 2>&1)
  status=$?
  assert_eq 0 "$status" "relocator count-only failed: $output" || return 1
  [[ "$output" == *"Files to relocate: 2"* ]] || fail "relocator count missing"
  assert_not_exists "$MOCK_DOCKER_LOG"
}

test_relocator_full_dry_run_storage_success() {
  setup_case || return 1
  set_env IMMICH_API_KEY 'key' || return 1
  export MOCK_CURL_MODE=success MOCK_COUNT=0
  local output status
  output=$(run_relocator --dry-run --full 2>&1)
  status=$?
  assert_eq 0 "$status" "storage dry-run failed: $output" || return 1
  [[ "$output" == *"Storage Template Migration job completed."* ]] || fail "completion message missing"
  assert_contains "$MOCK_CURL_LOG" '/api/jobs/storageTemplateMigration' || return 1
  assert_contains "$MOCK_CURL_LOG" '/api/queues/storageTemplateMigration' || return 1
  [[ "$output" == *"DRY-RUN: no changes made. Run without --dry-run to apply."* ]] || fail "core full dry-run did not run"
}

test_relocator_storage_errors() {
  setup_case || return 1
  set_env IMMICH_API_KEY 'key' || return 1
  export MOCK_COUNT=0
  local mode output status expected
  for mode in 401 paused invalid start_network status_network; do
    export MOCK_CURL_MODE="$mode"
    output=$(run_relocator --dry-run --full 2>&1)
    status=$?
    [[ $status -ne 0 ]] || fail "storage mode $mode returned zero"
    case "$mode" in
      401) expected='Invalid API key' ;;
      paused) expected='queue is paused' ;;
      invalid) expected='Could not parse queue status' ;;
      start_network) expected='Connection timeout or network error' ;;
      status_network) expected='Failed to query queue status' ;;
    esac
    [[ "$output" == *"$expected"* ]] || fail "storage mode $mode missing error: $expected; output: $output"
  done
}

test_relocator_zero_files_early_exit() {
  setup_case || return 1
  export MOCK_COUNT=0
  local output status
  output=$(run_relocator 2>&1)
  status=$?
  assert_eq 0 "$status" "zero-file run failed: $output" || return 1
  [[ "$output" == *"No files to relocate"* ]] || fail "zero-file message missing"
  assert_not_contains "$MOCK_DOCKER_LOG" 'compose stop' || return 1
  assert_not_contains "$MOCK_DOCKER_LOG" 'pg_dump' || return 1
  assert_not_contains "$MOCK_DOCKER_LOG" 'compose up' || return 1
}

test_relocator_full_run_backup_prune_and_restart() {
  setup_case || return 1
  export MOCK_COUNT=1
  make_source_file 'library/2026/photo.jpg' || return 1
  printf '%s
' "$CASE_DIR/source/library/2026/photo.jpg|personal" > "$MOCK_ROWS_FILE"
  mkdir -p "$CASE_DIR/db-backups" || return 1
  printf '%s
' 'old' > "$CASE_DIR/db-backups/immich_backup_20000101_000000.sql"
  printf '%s
' 'newer' > "$CASE_DIR/db-backups/immich_backup_20000102_000000.sql"
  local output status
  output=$(run_relocator 2>&1)
  status=$?
  assert_eq 0 "$status" "full relocator run failed: $output" || return 1
  assert_exists "$MOCK_STATE_DIR/stopped" || return 1
  assert_exists "$MOCK_STATE_DIR/started" || return 1
  assert_contains "$MOCK_DOCKER_LOG" 'compose stop immich-server' || return 1
  assert_contains "$MOCK_DOCKER_LOG" 'exec -e PGUSER -e PGPASSWORD -e PGDATABASE -e PGPORT immich_postgres pg_dump' || return 1
  assert_not_contains "$MOCK_DOCKER_LOG" 'test-password' || return 1
  assert_contains "$MOCK_DOCKER_ENV_LOG" 'PGPASSWORD_SET=1' || return 1
  assert_not_exists "$CASE_DIR/db-backups/immich_backup_20000101_000000.sql" || return 1
  assert_exists "$CASE_DIR/db-backups/immich_backup_20000102_000000.sql" || return 1
  local backups=("$CASE_DIR"/db-backups/immich_backup_*.sql)
  assert_eq 2 "${#backups[@]}" "backup retention count" || return 1
  assert_exists "$CASE_DIR/dest/2026/photo.jpg" || return 1
  assert_contains "$MOCK_PSQL_LOG" 'WITH updated AS' || return 1
  [[ "$output" == *"Moved + DB updated:       1"* ]] || fail "core.sh was not called by full run"
}

test_relocator_failed_pg_dump_cleans_and_restarts() {
  setup_case || return 1
  export MOCK_COUNT=1 MOCK_PG_DUMP_FAIL=1
  make_source_file 'library/2026/photo.jpg' || return 1
  printf '%s
' "$CASE_DIR/source/library/2026/photo.jpg|personal" > "$MOCK_ROWS_FILE"
  local output status
  output=$(run_relocator 2>&1)
  status=$?
  [[ $status -ne 0 ]] || fail "failed pg_dump returned zero"
  [[ "$output" == *"pg_dump"* ]] || fail "pg_dump failure message missing"
  assert_exists "$MOCK_STATE_DIR/stopped" || return 1
  assert_exists "$MOCK_STATE_DIR/started" || return 1
  shopt -s nullglob
  local backups=("$CASE_DIR"/db-backups/immich_backup_*.sql)
  shopt -u nullglob
  assert_eq 0 "${#backups[@]}" "partial backup was not removed" || return 1
  assert_exists "$CASE_DIR/source/library/2026/photo.jpg" || return 1
  assert_not_contains "$MOCK_PSQL_LOG" 'WITH updated AS' || return 1
}

test_relocator_core_count_failure_stops_before_docker() {
  setup_case || return 1
  export MOCK_PSQL_FAIL=count
  local output status
  output=$(run_relocator 2>&1)
  status=$?
  [[ $status -ne 0 ]] || fail "core count failure returned zero"
  [[ "$output" == *"Failed to count files to relocate"* ]] || fail "core count failure was not reported clearly"
  assert_not_contains "$MOCK_DOCKER_LOG" 'compose stop' || return 1
  assert_not_contains "$MOCK_DOCKER_LOG" 'pg_dump' || return 1
}

test_relocator_portable_count_extraction() {
  setup_case || return 1
  cat > "$CASE_DIR/bin/grep" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    -P|-oP) exit 2 ;;
  esac
done
exec /usr/bin/grep "$@"
EOF
  chmod +x "$CASE_DIR/bin/grep" || return 1
  export MOCK_COUNT=0
  local output status
  output=$(run_relocator 2>&1)
  status=$?
  assert_eq 0 "$status" "portable count run failed: $output" || return 1
  [[ "$output" == *"No files to relocate"* ]] || fail "portable count did not extract zero"
  assert_not_contains "$MOCK_DOCKER_LOG" 'compose stop'
}

run_test 'psql wrapper hides credentials and honors container' test_psql_wrapper
run_test 'core --help works without .env' test_core_help_without_env
run_test 'core rejects invalid EXTERNAL_LIBRARIES_COUNT' test_core_rejects_external_count
run_test 'core rejects invalid --limit' test_core_rejects_limit
run_test 'core rejects invalid OWNER_SHARED UUID' test_core_rejects_owner_uuid
run_test 'core rejects missing symlink' test_core_rejects_missing_symlink
run_test 'core normalizes SRC_DIR' test_core_normalizes_src_dir
run_test 'core count dry-run filters paths with starts_with' test_core_count_dry_run_filters_paths
run_test 'core full dry-run and footer' test_core_full_dry_run_and_footer
run_test 'core single-library apply and DB update' test_core_single_apply
run_test 'core skips existing destination and missing source' test_core_skips_existing_and_missing
run_test 'core multi-library routing uses anchored labels' test_core_multi_routing_and_anchored_labels
run_test 'core UserShared routing changes owner' test_core_user_shared_routing
run_test 'core FOLDER_RESTRUCTURE path' test_core_folder_restructure
run_test 'core RENAME_SED escapes labels' test_core_rename_sed_escapes_labels
run_test 'core handles spaces pipes and SQL wildcards' test_core_spaces_pipes_and_sql_wildcards
run_test 'core --limit avoids SIGPIPE' test_core_limit_inside_loop
run_test 'core DB failure restores file and exits nonzero' test_core_db_failure_restores_and_exits
run_test 'core constraint conflict restores file' test_core_constraint_conflict_restores
run_test 'core live lock blocks' test_core_live_lock_blocks
run_test 'core stale lock is cleaned' test_core_stale_lock_cleaned
run_test 'relocator --help works without .env' test_relocator_help_without_env
run_test 'relocator rejects invalid BACKUP_RETENTION_COUNT' test_relocator_rejects_retention
run_test 'relocator count-only avoids Docker' test_relocator_count_only_avoids_docker
run_test 'relocator full dry-run handles spaced JSON' test_relocator_full_dry_run_storage_success
run_test 'relocator storage job errors are friendly' test_relocator_storage_errors
run_test 'relocator zero files exits before stop and backup' test_relocator_zero_files_early_exit
run_test 'relocator full run backs up prunes and restarts' test_relocator_full_run_backup_prune_and_restart
run_test 'relocator failed pg_dump cleans up and restarts' test_relocator_failed_pg_dump_cleans_and_restarts
run_test 'relocator core count failure stops before Docker' test_relocator_core_count_failure_stops_before_docker
run_test 'relocator count extraction needs no GNU grep' test_relocator_portable_count_extraction

printf 'Passed: %d, Failed: %d
' "$PASSED" "$FAILED"
[[ "$FAILED" -eq 0 ]]
