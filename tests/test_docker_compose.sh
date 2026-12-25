#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRYPOINT="$ROOT_DIR/docker-entrypoint.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

MOCK_BIN="$TMP_DIR/bin"
mkdir -p "$MOCK_BIN"
TESTS=0
OUTPUT=""
STATUS=0
TEST_ENV=()

fail() {
  printf 'FAIL: %s
' "$1" >&2
  if [[ -n "$OUTPUT" ]]; then
    printf '%s
' "$OUTPUT" >&2
  fi
  exit 1
}

pass() {
  TESTS=$((TESTS + 1))
  printf 'ok %d - %s
' "$TESTS" "$1"
}

reset_case() {
  CASE_DIR="$TMP_DIR/case-$TESTS"
  mkdir -p "$CASE_DIR"
  ARGS_FILE="$CASE_DIR/relocator-args"
  CROND_ARGS_FILE="$CASE_DIR/crond-args"
  TEST_ENV=()
  OUTPUT=""
  STATUS=0
}

make_app() {
  local app="$1"
  mkdir -p "$app"
  cat > "$app/relocator.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
: > "${MOCK_ARGS_FILE:?MOCK_ARGS_FILE not set}"
if (( $# )); then
  printf '%s
' "$@" > "$MOCK_ARGS_FILE"
fi
EOF
  chmod +x "$app/relocator.sh"
}

make_crond_mock() {
  cat > "$MOCK_BIN/crond" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
: > "${MOCK_CROND_ARGS:?MOCK_CROND_ARGS not set}"
if (( $# )); then
  printf '%s
' "$@" > "$MOCK_CROND_ARGS"
fi
EOF
  chmod +x "$MOCK_BIN/crond"
}

write_env() {
  local app="$1"
  local src="$2"
  local upload="$3"
  printf 'SRC_DIR=%q
UPLOAD_MOUNT=%q
' "$src" "$upload" > "$app/.env"
}

run_entrypoint() {
  local app="$1"
  shift
  set +e
  OUTPUT=$(env     PATH="$MOCK_BIN:$PATH"     RELOCATOR_APP_DIR="$app"     MOCK_ARGS_FILE="$ARGS_FILE"     MOCK_CROND_ARGS="$CROND_ARGS_FILE"     "${TEST_ENV[@]}"     "$ENTRYPOINT" "$@" 2>&1)
  STATUS=$?
  set -e
}

assert_args() {
  local expected="$1"
  local actual=""
  [[ -f "$ARGS_FILE" ]] || fail 'mock relocator was not invoked'
  actual="$(cat "$ARGS_FILE")"
  [[ "$actual" == "$expected" ]] || fail "unexpected relocator args: $actual"
}

test_compose_config() {
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    printf 'skip - docker compose unavailable
'
    return
  fi
  local env_file="$TMP_DIR/compose.env"
  printf 'TZ=UTC
CRON_SCHEDULE=
' > "$env_file"
  (cd "$ROOT_DIR" && docker compose -f docker-compose.yml --env-file "$env_file" config >/dev/null)     || fail 'docker compose config rejected docker-compose.yml'
  pass 'docker compose config accepts docker-compose.yml'
}

test_dockerfile_copy_sources() {
  [[ -f "$ROOT_DIR/Dockerfile" ]] || fail 'Dockerfile is missing'
  local sources
  sources="$(awk '$1 == "COPY" { for (i = 2; i < NF; i++) print $i }' "$ROOT_DIR/Dockerfile")"
  [[ -n "$sources" ]] || fail 'Dockerfile has no COPY sources to check'
  local required
  for required in relocator.sh core.sh reverse.sh psql docker-entrypoint.sh; do
    grep -Fxq "$required" <<< "$sources" || fail "Dockerfile does not COPY required source: $required"
  done
  local source
  while IFS= read -r source; do
    [[ -f "$ROOT_DIR/$source" ]] || fail "COPY source is missing: $source"
  done <<< "$sources"
  pass 'Dockerfile COPY sources exist'
}

test_creates_symlink() {
  reset_case
  local app="$CASE_DIR/app"
  local upload="$CASE_DIR/upload"
  local src="$CASE_DIR/src/library"
  make_app "$app"
  mkdir -p "$upload"
  write_env "$app" "$src" "$upload"

  run_entrypoint "$app" --dry-run

  [[ $STATUS -eq 0 ]] || fail 'symlink creation run failed'
  [[ -L "$src" ]] || fail 'entrypoint did not create the source symlink'
  [[ "$(readlink "$src")" == "$upload" ]] || fail 'symlink points to the wrong target'
  assert_args '--dry-run'
  pass 'entrypoint creates a missing symlink'
}

test_keeps_matching_symlink() {
  reset_case
  local app="$CASE_DIR/app"
  local upload="$CASE_DIR/upload"
  local src="$CASE_DIR/src/library"
  make_app "$app"
  mkdir -p "$upload" "$(dirname "$src")"
  ln -s "$upload" "$src"
  write_env "$app" "$src" "$upload"

  run_entrypoint "$app" --dry-run

  [[ $STATUS -eq 0 ]] || fail 'matching symlink run failed'
  [[ "$(readlink "$src")" == "$upload" ]] || fail 'matching symlink was changed'
  [[ "$OUTPUT" != *WARNING* ]] || fail 'matching symlink produced a warning'
  pass 'entrypoint keeps a matching symlink'
}

test_warns_on_mismatched_symlink() {
  reset_case
  local app="$CASE_DIR/app"
  local upload="$CASE_DIR/upload"
  local other="$CASE_DIR/other"
  local src="$CASE_DIR/src/library"
  make_app "$app"
  mkdir -p "$upload" "$other" "$(dirname "$src")"
  ln -s "$other" "$src"
  write_env "$app" "$src" "$upload"

  run_entrypoint "$app" --dry-run

  [[ $STATUS -eq 0 ]] || fail 'mismatched symlink run failed'
  [[ "$(readlink "$src")" == "$other" ]] || fail 'mismatched symlink was replaced'
  [[ "$OUTPUT" == *WARNING* ]] || fail 'mismatched symlink did not warn'
  pass 'entrypoint warns without replacing a mismatched symlink'
}

test_refuses_regular_directory() {
  reset_case
  local app="$CASE_DIR/app"
  local upload="$CASE_DIR/upload"
  local src="$CASE_DIR/src/library"
  make_app "$app"
  mkdir -p "$upload" "$src"
  write_env "$app" "$src" "$upload"

  run_entrypoint "$app" --dry-run

  [[ $STATUS -eq 1 ]] || fail 'regular directory was not refused with exit 1'
  [[ "$OUTPUT" == *ERROR* ]] || fail 'regular directory refusal did not print ERROR'
  [[ -d "$src" && ! -L "$src" ]] || fail 'regular directory was changed'
  [[ ! -e "$ARGS_FILE" ]] || fail 'relocator ran after symlink refusal'
  pass 'entrypoint refuses to overwrite a regular directory'
}

test_help_skips_setup_and_forwards() {
  reset_case
  local app="$CASE_DIR/app"
  local upload="$CASE_DIR/upload"
  local src="$CASE_DIR/src/library"
  make_app "$app"
  mkdir -p "$upload" "$src"
  printf 'this is not valid bash
' > "$app/.env"
  TEST_ENV=("SRC_DIR=$src" "UPLOAD_MOUNT=$upload")

  run_entrypoint "$app" --help

  [[ $STATUS -eq 0 ]] || fail '--help did not reach the mock relocator'
  assert_args '--help'
  [[ -d "$src" && ! -L "$src" ]] || fail '--help changed the source path'
  pass '--help skips environment and symlink setup'
}

test_one_shot_forwards_dry_run() {
  reset_case
  local app="$CASE_DIR/app"
  make_app "$app"

  run_entrypoint "$app" --dry-run

  [[ $STATUS -eq 0 ]] || fail 'one-shot --dry-run failed'
  assert_args '--dry-run'
  pass 'one-shot mode forwards --dry-run'
}

test_rejects_invalid_cron() {
  local schedule
  for schedule in 'bad' '* * * * * ; rm -rf /'; do
    reset_case
    local app="$CASE_DIR/app"
    local crontab="$CASE_DIR/crontab"
    make_app "$app"
    TEST_ENV=("CRON_SCHEDULE=$schedule" "CRONTAB_FILE=$crontab")

    run_entrypoint "$app"

    [[ $STATUS -eq 1 ]] || fail "invalid CRON_SCHEDULE was accepted: $schedule"
    [[ "$OUTPUT" == *CRON_SCHEDULE* ]] || fail 'invalid cron error did not name CRON_SCHEDULE'
    [[ ! -e "$crontab" ]] || fail 'invalid cron wrote a crontab'
    [[ ! -e "$CROND_ARGS_FILE" ]] || fail 'invalid cron invoked crond'
  done
  pass 'scheduled mode rejects invalid CRON_SCHEDULE values'
}

test_accepts_valid_cron() {
  reset_case
  local app="$CASE_DIR/app"
  local crontab="$CASE_DIR/crontab"
  make_app "$app"
  make_crond_mock
  TEST_ENV=("CRON_SCHEDULE=0 3 * * *" "CRONTAB_FILE=$crontab")

  run_entrypoint "$app"

  [[ $STATUS -eq 0 ]] || fail 'valid CRON_SCHEDULE was rejected'
  [[ -f "$crontab" ]] || fail 'valid cron did not write a crontab'
  grep -F "0 3 * * * $app/relocator.sh >> /proc/1/fd/1 2>&1" "$crontab" >/dev/null     || fail 'crontab does not contain the expected command'
  [[ "$(cat "$CROND_ARGS_FILE")" == $'-f
-l
2' ]] || fail 'crond did not receive -f -l 2'
  [[ "$OUTPUT" == *'0 3 * * *'* ]] || fail 'schedule was not logged'
  [[ ! -e "$ARGS_FILE" ]] || fail 'scheduled mode invoked one-shot relocator'
  pass 'scheduled mode writes crontab and execs crond'
}

test_cron_creates_symlink() {
  reset_case
  local app="$CASE_DIR/app"
  local upload="$CASE_DIR/upload"
  local src="$CASE_DIR/src/library"
  local crontab="$CASE_DIR/crontab"
  make_app "$app"
  make_crond_mock
  mkdir -p "$upload"
  write_env "$app" "$src" "$upload"
  TEST_ENV=("CRON_SCHEDULE=0 3 * * *" "CRONTAB_FILE=$crontab")

  run_entrypoint "$app"

  [[ $STATUS -eq 0 ]] || fail 'cron symlink run failed'
  [[ -L "$src" ]] || fail 'scheduled mode did not create the source symlink'
  [[ "$(readlink "$src")" == "$upload" ]] || fail 'scheduled mode created the wrong symlink target'
  [[ -f "$crontab" ]] || fail 'scheduled mode did not write a crontab after symlink setup'
  [[ -f "$CROND_ARGS_FILE" ]] || fail 'scheduled mode did not exec crond'
  pass 'scheduled mode creates a missing symlink before crond'
}

test_compose_config
test_dockerfile_copy_sources
test_creates_symlink
test_keeps_matching_symlink
test_warns_on_mismatched_symlink
test_refuses_regular_directory
test_help_skips_setup_and_forwards
test_one_shot_forwards_dry_run
test_rejects_invalid_cron
test_accepts_valid_cron
test_cron_creates_symlink

printf '1..%d
' "$TESTS"
