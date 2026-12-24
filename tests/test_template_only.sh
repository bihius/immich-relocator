#!/bin/bash
# Tests for the --template-only flag in relocator.sh (issue #9).
# Pure bash, all external commands mocked. No network, no docker, no real .env.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); echo "ok - $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }

assert_rc() { # $1 expected, $2 actual, $3 label
  [[ "$2" -eq "$1" ]] && pass "$3 (rc=$2)" || { fail "$3 (expected rc=$1, got rc=$2)"; echo "output: $OUT"; }
}
assert_contains() { # $1 haystack, $2 needle, $3 label
  case "$1" in
    *"$2"*) pass "$3" ;;
    *) fail "$3 (missing: $2)"; echo "output: $1" ;;
  esac
}
assert_not_contains() {
  case "$1" in
    *"$2"*) fail "$3 (unexpected: $2)"; echo "output: $1" ;;
    *) pass "$3" ;;
  esac
}

# Build isolated sandbox: copy of relocator.sh, .env, dummy core.sh, mock bin.
# Usage: setup <immich_api_key>
setup() {
  T=$(mktemp -d)
  mkdir -p "$T/bin" "$T/state" "$T/compose" "$T/upload"
  cp "$ROOT/relocator.sh" "$T/relocator.sh"
  cat > "$T/.env" <<EOF
COMPOSE_DIR="$T/compose"
UPLOAD_MOUNT="$T/upload"
BACKUP_RETENTION_COUNT=3
IMMICH_API_KEY="$1"
IMMICH_API_URL="http://immich.test:2283"
EOF
  cat > "$T/core.sh" <<'EOF'
#!/bin/bash
echo "core.sh $*" >> "$MOCK_LOG"
echo "Files to relocate: 5"
EOF
  chmod +x "$T/core.sh"

  # Mock curl: logs request, returns canned responses.
  cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
log="${MOCK_LOG:?}"
url=""
method="GET"
while [[ $# -gt 0 ]]; do
  case "$1" in
    -s) shift ;;
    -m) shift 2 ;;
    -w) shift 2 ;;
    -o) shift 2 ;;
    -X) method="$2"; echo "method: $method" >> "$log"; shift 2 ;;
    -H) echo "header: $2" >> "$log"; shift 2 ;;
    -d) echo "data: $2" >> "$log"; shift 2 ;;
    http://*|https://*) url="$1"; echo "url: $url" >> "$log"; shift ;;
    *) shift ;;
  esac
done
if [[ "$url" == *"/api/jobs/"* ]]; then
  printf '%s' "${MOCK_PUT_CODE:-200}"
  exit 0
fi
if [[ "$url" == *"/api/queues/"* ]]; then
  n=$(cat "${MOCK_STATE:?}/queue_count" 2>/dev/null || echo 0)
  n=$((n + 1))
  echo "$n" > "$MOCK_STATE/queue_count"
  if [[ "${MOCK_QUEUE_PAUSED:-false}" == true ]]; then
    echo '{"active":0,"waiting":0,"isPaused":true}'
  elif [[ "$n" -eq 1 ]]; then
    echo '{"active":1,"waiting":0,"isPaused":false}'
  else
    echo '{"active":0,"waiting":0,"isPaused":false}'
  fi
  exit 0
fi
echo "mock curl: unexpected url: $url" >&2
exit 1
EOF
  cat > "$T/bin/sleep" <<'EOF'
#!/bin/bash
echo "sleep $*" >> "$MOCK_LOG"
exit 0
EOF
  cat > "$T/bin/docker" <<'EOF'
#!/bin/bash
echo "docker $*" >> "$MOCK_LOG"
exit 0
EOF
  chmod +x "$T/bin/curl" "$T/bin/sleep" "$T/bin/docker"
  : > "$T/log"
}

teardown() { rm -rf "$T"; }

# Run relocator in sandbox.
# Usage: run_relocator [args...]
run_relocator() {
  OUT=$(cd "$T" && env PATH="$T/bin:$PATH" MOCK_LOG="$T/log" MOCK_STATE="$T/state" \
    bash ./relocator.sh "$@" 2>&1)
  RC=$?
}

echo "--- test 1: --template-only without IMMICH_API_KEY fails"
setup ""
run_relocator --template-only
assert_rc 1 "$RC" "exit 1 when IMMICH_API_KEY empty"
assert_contains "$OUT" "ERROR: --template-only requires IMMICH_API_KEY to be set in .env." "error message"
assert_not_contains "$(cat "$T/log")" "curl" "no curl called"
assert_not_contains "$(cat "$T/log")" "docker" "no docker called"
assert_not_contains "$(cat "$T/log")" "core.sh" "no core.sh called"
teardown

echo "--- test 2: --template-only --dry-run fails"
setup "test-key-123"
run_relocator --template-only --dry-run
assert_rc 1 "$RC" "exit 1 for --template-only --dry-run"
assert_contains "$OUT" "ERROR: --template-only cannot be combined with --dry-run." "error message"
assert_not_contains "$(cat "$T/log")" "curl" "no curl called"
assert_not_contains "$(cat "$T/log")" "docker" "no docker called"
assert_not_contains "$(cat "$T/log")" "core.sh" "no core.sh called"
teardown

echo "--- test 3: --template-only succeeds, queue drains active=1 -> 0"
setup "test-key-123"
run_relocator --template-only
assert_rc 0 "$RC" "exit 0 on success"
assert_contains "$OUT" "Storage Template Migration job complete." "completion message"
LOG=$(cat "$T/log")
assert_contains "$LOG" "method: PUT" "PUT method used"
assert_contains "$LOG" "url: http://immich.test:2283/api/jobs/storageTemplateMigration" "job endpoint hit"
assert_contains "$LOG" "header: x-api-key: test-key-123" "x-api-key header sent"
assert_contains "$LOG" 'data: {"command": "start", "force": true}' "JSON body sent"
assert_not_contains "$LOG" "core.sh" "core.sh never called"
assert_not_contains "$LOG" "docker" "docker never called"
teardown

echo "--- test 4: --template-only fails on HTTP 401"
setup "bad-key"
OUT=$(cd "$T" && env PATH="$T/bin:$PATH" MOCK_LOG="$T/log" MOCK_STATE="$T/state" \
  MOCK_PUT_CODE=401 bash ./relocator.sh --template-only 2>&1)
RC=$?
assert_rc 1 "$RC" "exit 1 on HTTP 401"
assert_contains "$OUT" "ERROR: Invalid API key." "401 error message"
teardown

echo "--- test 5: --template-only fails when queue isPaused=true"
setup "test-key-123"
OUT=$(cd "$T" && env PATH="$T/bin:$PATH" MOCK_LOG="$T/log" MOCK_STATE="$T/state" \
  MOCK_QUEUE_PAUSED=true bash ./relocator.sh --template-only 2>&1)
RC=$?
assert_rc 1 "$RC" "exit 1 when queue paused"
assert_contains "$OUT" "ERROR: Storage Template Migration queue is paused." "paused error message"
teardown

echo "--- test 6: default --dry-run still calls core.sh --dry-run"
setup ""
run_relocator --dry-run
assert_rc 0 "$RC" "exit 0 for plain --dry-run"
assert_contains "$(cat "$T/log")" "core.sh --dry-run" "core.sh --dry-run called"
teardown

echo ""
echo "passed: $PASS, failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
