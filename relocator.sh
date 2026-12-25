#!/bin/bash
set -euo pipefail

# --- Locate .env (resolves to the directory containing this script) ------------
CORE_SCRIPT_DIR="${CORE_SCRIPT_DIR:-$(cd "$(dirname "$0")" && pwd)}"
for arg in "$@"; do
  if [[ "$arg" == "--help" ]]; then
    exec "$CORE_SCRIPT_DIR/core.sh" --help
  fi
done

if [[ ! -f "$CORE_SCRIPT_DIR/.env" ]]; then
  echo "ERROR: .env file not found: $CORE_SCRIPT_DIR/.env" >&2
  exit 1
fi
source "$CORE_SCRIPT_DIR/.env"

: "${COMPOSE_DIR:?ERROR: COMPOSE_DIR not set in .env}"
: "${UPLOAD_MOUNT:?ERROR: UPLOAD_MOUNT not set in .env}"
: "${BACKUP_RETENTION_COUNT:?ERROR: BACKUP_RETENTION_COUNT not set in .env}"
if [[ ! "$BACKUP_RETENTION_COUNT" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: BACKUP_RETENTION_COUNT must be a positive integer, got: '$BACKUP_RETENTION_COUNT'" >&2
  exit 1
fi
# IMMICH_API_KEY is optional — leave empty to skip storage template migration
IMMICH_API_KEY="${IMMICH_API_KEY:-}"
# POSTGRES_CONTAINER defaults to immich_postgres if not set
POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-immich_postgres}"
export PGUSER PGPASSWORD PGDATABASE PGPORT

# --- Ensure psql wrapper is in PATH ---------------------------------------------
export PATH="$CORE_SCRIPT_DIR:$PATH"

# --- Detect flags ---------------------------------------------------------------
IS_DRY_RUN=false
IS_FULL=false
IS_TEMPLATE_ONLY=false
IS_REVERSE=false
PASS_ARGS=()
for arg in "$@"; do
  [[ "$arg" == "--dry-run" ]] && IS_DRY_RUN=true
  [[ "$arg" == "--full" ]] && IS_FULL=true
  [[ "$arg" == "--template-only" ]] && IS_TEMPLATE_ONLY=true
  if [[ "$arg" == "--reverse" ]]; then
    IS_REVERSE=true
  else
    PASS_ARGS+=("$arg")
  fi
done

if [[ "$IS_TEMPLATE_ONLY" == true && "$IS_REVERSE" == true ]]; then
  echo "ERROR: --template-only cannot be combined with --reverse." >&2
  exit 1
fi

# --- Helper: run storage template migration job ---------------------------------
run_storage_template_job() {
  local api_url="${IMMICH_API_URL:-http://localhost:2283}"
  local max_wait_seconds=3600
  local elapsed=0
  local http_code
  local status
  local active
  local waiting
  local is_paused
  local curl_status

  echo "Running Storage Template Migration job... this may take a while depending on your library size."

  http_code=$(curl -s -m 30 -w '%{http_code}' -o /dev/null -X PUT "${api_url}/api/jobs/storageTemplateMigration" \
    -H "x-api-key: $IMMICH_API_KEY" \
    -H "Content-Type: application/json" \
    -d '{"command": "start", "force": true}') || http_code=000

  if [[ "$http_code" == "000" ]]; then
    echo "ERROR: Connection timeout or network error." >&2
    echo "       Check IMMICH_API_URL (${api_url}) is reachable." >&2
    exit 1
  elif [[ "$http_code" == "401" ]]; then
    echo "ERROR: Invalid API key. Check IMMICH_API_KEY in .env." >&2
    exit 1
  elif [[ "$http_code" != "200" ]] && [[ "$http_code" != "201" ]]; then
    echo "ERROR: Failed to start Storage Template Migration job (HTTP $http_code)." >&2
    echo "       Check IMMICH_API_URL (${api_url}) and IMMICH_API_KEY in .env." >&2
    exit 1
  fi

  while true; do
    curl_status=0
    status=$(curl -s -m 30 "${api_url}/api/queues/storageTemplateMigration" \
      -H "x-api-key: $IMMICH_API_KEY" 2>&1) || curl_status=$?
    if [[ "$curl_status" -ne 0 || -z "$status" ]]; then
      echo "ERROR: Failed to query queue status." >&2
      echo "       Immich server may be unavailable." >&2
      exit 1
    fi

    active=$(printf '%s\n' "$status" | grep -o '"active"[[:space:]]*:[[:space:]]*[0-9]*' | cut -d: -f2 | tr -d '[:space:]' || true)
    waiting=$(printf '%s\n' "$status" | grep -o '"waiting"[[:space:]]*:[[:space:]]*[0-9]*' | cut -d: -f2 | tr -d '[:space:]' || true)
    is_paused=$(printf '%s\n' "$status" | grep -o '"isPaused"[[:space:]]*:[[:space:]]*[^,}]*' | cut -d: -f2 | tr -d '[:space:]"' || true)

    if [[ -z "$active" || -z "$waiting" || -z "$is_paused" ]]; then
      echo "ERROR: Could not parse queue status. Immich may have changed its API format." >&2
      exit 1
    fi

    if [[ "$is_paused" == "true" ]]; then
      echo "ERROR: Storage Template Migration queue is paused." >&2
      echo "       Please unpause it in Immich GUI: Administration -> Jobs" >&2
      exit 1
    fi

    if [[ "$active" == "0" && "$waiting" == "0" ]]; then
      echo "Storage Template Migration job completed."
      break
    fi

    elapsed=$((elapsed + 10))
    if [[ $elapsed -ge $max_wait_seconds ]]; then
      echo "ERROR: Storage Template Migration job did not complete within $((max_wait_seconds / 60)) minutes." >&2
      echo "       Check Immich logs for job status." >&2
      exit 1
    fi

    sleep 10
  done
}

# --- TEMPLATE-ONLY: run Storage Template Migration job only, then exit ----------
if [[ "$IS_TEMPLATE_ONLY" == true ]]; then
  if [[ "$IS_DRY_RUN" == true ]]; then
    echo "ERROR: --template-only cannot be combined with --dry-run." >&2
    exit 1
  fi
  if [[ -z "$IMMICH_API_KEY" ]]; then
    echo "ERROR: --template-only requires IMMICH_API_KEY to be set in .env." >&2
    exit 1
  fi
  run_storage_template_job
  echo "Storage Template Migration job complete."
  exit 0
fi

# --- Validate --limit flag early -----------------------------------------------
args=("$@")
for i in "${!args[@]}"; do
  if [[ "${args[$i]}" == "--limit" ]]; then
    limit_val="${args[$((i + 1))]:-}"
    if [[ ! "$limit_val" =~ ^[0-9]+$ ]] || [[ "$limit_val" -le 0 ]]; then
      echo "ERROR: --limit requires a positive integer, got: '$limit_val'" >&2
      exit 1
    fi
    break
  fi
done

# --- REVERSE dry-run (count only or full): no server or STM job needed ----------
if [[ "$IS_REVERSE" == true && "$IS_DRY_RUN" == true ]]; then
  cd "$CORE_SCRIPT_DIR"
  if [[ "$IS_FULL" == true ]]; then
    ./reverse.sh --dry-run --full ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
  else
    ./reverse.sh --dry-run ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
  fi
  exit 0
fi

# --- DRY-RUN (count only) -------------------------------------------------------
if [[ "$IS_DRY_RUN" == true && "$IS_FULL" != true ]]; then
  cd "$CORE_SCRIPT_DIR"
  ./core.sh --dry-run "$@"
  echo ""
  echo "NOTE: Use the --dry-run --full flag for more detailed results. Mind that using --full may also execute a Storage Template Migration job, if you configured your .env file to allow it."
  echo "A Storage Template Migration job may take time, depending on the amount of media you have."
  echo "Even when using --dry-run --full, your actual files will still not be relocated to the external libraries."
  exit 0
fi

# --- Verify immich-server is running (needed for API calls) ---------------------
cd "$COMPOSE_DIR"
if ! grep -q . < <(docker compose ps immich-server --status running --quiet 2>/dev/null); then
  echo "ERROR: immich-server is not running." >&2
  echo "       Please make sure your Immich stack is fully up before running this script." >&2
  echo "       Start it with: cd $COMPOSE_DIR && docker compose up -d" >&2
  exit 1
fi

# --- DRY-RUN --full -------------------------------------------------------------
if [[ "$IS_DRY_RUN" == true && "$IS_FULL" == true ]]; then
  if [[ -n "$IMMICH_API_KEY" ]]; then
    run_storage_template_job
  fi
  cd "$CORE_SCRIPT_DIR"
  ./core.sh --dry-run --full "$@"
  exit 0
fi

# --- FULL RUN -------------------------------------------------------------------
if [[ "$IS_REVERSE" != true ]] && [[ -n "$IMMICH_API_KEY" ]]; then
  run_storage_template_job
fi

# --- Quick check: skip if 0 files to relocate ----------------------------------
cd "$CORE_SCRIPT_DIR"
if [[ "$IS_REVERSE" == true ]]; then
  if ! COUNT=$(./reverse.sh --dry-run ${PASS_ARGS[@]+"${PASS_ARGS[@]}"} 2>/dev/null | sed -n 's/.*Files to relocate (reverse): \([0-9][0-9]*\).*/\1/p'); then
    echo "ERROR: Failed to count files for reverse relocation." >&2
    exit 1
  fi
  if [[ ! "$COUNT" =~ ^[0-9]+$ ]]; then
    echo "ERROR: Could not parse reverse relocation count." >&2
    exit 1
  fi
  if [[ "$COUNT" == "0" ]]; then
    echo "[relocator] No files to relocate (reverse). Exiting without stopping server or backing up database."
    exit 0
  fi
else
  if ! COUNT_OUTPUT=$(./core.sh --dry-run); then
    echo "ERROR: Failed to count files to relocate." >&2
    exit 1
  fi
  COUNT=$(printf '%s\n' "$COUNT_OUTPUT" | sed -n 's/.*Files to relocate: \([0-9][0-9]*\).*/\1/p')
  if [[ -z "$COUNT" ]]; then
    echo "ERROR: Could not parse file count from core.sh output." >&2
    exit 1
  fi
  if [[ "$COUNT" == "0" ]]; then
    echo "[relocator] No files to relocate. Exiting without stopping server or backing up database."
    exit 0
  fi
fi

# --- Shut down immich-server container  -----------------------------------------
cd "$COMPOSE_DIR"
trap 'echo "[relocator] Restarting immich-server..." >&2; cd "$COMPOSE_DIR" && docker compose up -d immich-server 2>/dev/null || true' EXIT
docker compose stop immich-server

# --- Create db backup -----------------------------------------------------------
mkdir -p "$CORE_SCRIPT_DIR/db-backups"
BACKUP_FILE="$CORE_SCRIPT_DIR/db-backups/immich_backup_$(date +%Y%m%d_%H%M%S).sql"
if ! docker exec -e PGUSER -e PGPASSWORD -e PGDATABASE -e PGPORT "$POSTGRES_CONTAINER" pg_dump > "$BACKUP_FILE"; then
  echo "ERROR: pg_dump failed. Removing incomplete backup." >&2
  rm -f "$BACKUP_FILE"
  exit 1
fi

# --- Verify backup integrity ----------------------------------------------------
if [[ ! -s "$BACKUP_FILE" ]] || ! grep -q "PostgreSQL database dump complete" "$BACKUP_FILE"; then
  echo "ERROR: Database backup appears truncated or empty. Aborting." >&2
  echo "       File: $BACKUP_FILE" >&2
  rm -f "$BACKUP_FILE"
  exit 1
fi

# --- Prune old backups  ---------------------------------------------------------
# Timestamped names sort oldest first; never remove the new backup.
shopt -s nullglob
backups=("$CORE_SCRIPT_DIR"/db-backups/immich_backup_*.sql)
shopt -u nullglob
backup_count=${#backups[@]}
if (( backup_count > BACKUP_RETENTION_COUNT )); then
  delete_count=$((backup_count - BACKUP_RETENTION_COUNT))
  for backup in "${backups[@]}"; do
    if (( delete_count == 0 )); then
      break
    fi
    if [[ "$backup" == "$BACKUP_FILE" ]]; then
      continue
    fi
    rm -f -- "$backup"
    delete_count=$((delete_count - 1))
  done
fi

# --- Launch the core script  ----------------------------------------------------
cd "$CORE_SCRIPT_DIR"
if [[ "$IS_REVERSE" == true ]]; then
  ./reverse.sh ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
else
  ./core.sh "$@"

  # --- Delete empty directories located in Immich's internal library folder  ------
  find "$UPLOAD_MOUNT/library" -mindepth 1 -type d -empty -delete 2>/dev/null || true
fi
