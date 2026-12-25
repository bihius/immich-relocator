#!/usr/bin/env bash
#
# Immich Relocator — Reverse Relocation
#
# Relocates assets from configured External Libraries back into Immich's
# internal library/ folder and updates the Immich DB (originalPath,
# isExternal = FALSE, libraryId = NULL). ownerId and checksum are preserved.
#
# Options:
#   --dry-run       Count-only: prints total files to relocate, no side effects
#   --full          With --dry-run: prints per-file planned moves
#   --limit N       Process only the first N files
#   --verbose       Log every file processed
#   --library NAME  Reverse only the named configured external library
#   --help          Show this help and exit
#
# Requires: psql in PATH (either system psql or a docker-exec wrapper)

set -euo pipefail

# --- Help before sourcing .env ---
for arg in "$@"; do
  if [[ "$arg" == "--help" ]]; then
    sed -n '2,16p' "$0" | sed 's/^# \?//'
    exit 0
  fi
done

# --- Load config ---
ENV_FILE="$(dirname "$0")/.env"
if [[ ! -f "$ENV_FILE" ]]; then
  echo "ERROR: .env file not found at $ENV_FILE. Copy .env.example and configure it." >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$(dirname "$0")/.env"

# --- Validate required config (fail fast) ---
: "${SRC_DIR:?ERROR: SRC_DIR not set in .env}"
: "${UPLOAD_MOUNT:?ERROR: UPLOAD_MOUNT not set in .env}"
: "${EXTERNAL_LIBRARIES_COUNT:?ERROR: EXTERNAL_LIBRARIES_COUNT not set in .env}"
: "${OWNER_SHARED:?ERROR: OWNER_SHARED not set in .env}"
: "${PGDATABASE:?ERROR: PGDATABASE not set in .env}"
: "${PGUSER:?ERROR: PGUSER not set in .env}"
: "${PGPORT:?ERROR: PGPORT not set in .env}"
: "${PGPASSWORD:?ERROR: PGPASSWORD not set in .env}"

if [[ ! "$EXTERNAL_LIBRARIES_COUNT" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: EXTERNAL_LIBRARIES_COUNT must be a positive integer, got: '$EXTERNAL_LIBRARIES_COUNT'" >&2
  exit 1
fi

if [[ "$EXTERNAL_LIBRARIES_COUNT" -eq 1 ]]; then
  : "${SINGLE_LIB_NAME:?ERROR: SINGLE_LIB_NAME not set in .env (required when EXTERNAL_LIBRARIES_COUNT=1)}"
  : "${SINGLE_DEST:?ERROR: SINGLE_DEST not set in .env (required when EXTERNAL_LIBRARIES_COUNT=1)}"
else
  for i in $(seq 1 "$EXTERNAL_LIBRARIES_COUNT"); do
    var="USER_${i}_LIB_NAME"; : "${!var:?ERROR: $var not set in .env}"
    var="USER_${i}_DEST";    : "${!var:?ERROR: $var not set in .env}"
    var="USER_${i}_LABEL";   : "${!var:?ERROR: $var not set in .env}"
  done
  if [[ "$OWNER_SHARED" != "00000000-0000-0000-0000-000000000000" ]]; then
    : "${DEST_SHARED:?ERROR: DEST_SHARED not set in .env}"
    : "${LIBRARY_NAME_SHARED:?ERROR: LIBRARY_NAME_SHARED not set in .env}"
  fi
fi

# Normalize SRC_DIR (trailing slash)
SRC_DIR="${SRC_DIR%/}/"

# --- Parse args ---
DRY_RUN=false
VERBOSE=false
FULL=false
LIMIT=0
LIB_FILTER=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    --full)    FULL=true; shift ;;
    --verbose) VERBOSE=true; shift ;;
    --limit)
      LIMIT="${2:?ERROR: --limit requires a number}"
      if [[ ! "$LIMIT" =~ ^[0-9]+$ ]] || [[ "$LIMIT" -le 0 ]]; then
        echo "ERROR: --limit requires a positive integer, got: '$LIMIT'" >&2
        exit 1
      fi
      shift 2 ;;
    --library)
      LIB_FILTER="${2:?ERROR: --library requires a name}"
      shift 2 ;;
    --help)
      sed -n '2,16p' "$0" | sed 's/^# \?//'
      exit 0 ;;
    *) echo "ERROR: unknown arg: $1" >&2; exit 1 ;;
  esac
done

# --- Helpers ---
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
vlog() { if [[ "$VERBOSE" == true ]]; then log "$@"; fi; }

# --- Lock file (same atomic noclobber lock as core.sh) ---
LOCK_FILE="$(dirname "$0")/.lock"
while true; do
  if ( set -C; echo $$ > "$LOCK_FILE" ) 2>/dev/null; then
    break
  fi
  lock_pid=$(cat "$LOCK_FILE" 2>/dev/null || echo "")
  if [[ -z "$lock_pid" ]] || ! kill -0 "$lock_pid" 2>/dev/null; then
    rm -f "$LOCK_FILE"
    continue
  fi
  echo "ERROR: another instance is running (PID $lock_pid)" >&2
  exit 1
done
trap 'rm -f "$LOCK_FILE"' EXIT

export LC_ALL=C
export PGDATABASE PGUSER PGPORT PGPASSWORD
if [[ -n "${PGHOST:-}" ]]; then export PGHOST; fi
POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-immich_postgres}"
export POSTGRES_CONTAINER

# --- Verify symlink exists ---
SYMLINK_PATH="${SRC_DIR%/}"
if [[ ! -L "$SYMLINK_PATH" ]]; then
  echo "ERROR: Symlink $SYMLINK_PATH not found. Create it: sudo ln -s $UPLOAD_MOUNT $SYMLINK_PATH" >&2
  exit 1
fi

# --- Determine if shared library is enabled ---
ENABLE_SHARED=false
if [[ "$OWNER_SHARED" != "00000000-0000-0000-0000-000000000000" ]] \
   && [[ "$EXTERNAL_LIBRARIES_COUNT" -gt 1 ]]; then
  ENABLE_SHARED=true
fi

# --- Build library config arrays ---
# LIB_TARGETS entries: "label:<LABEL>" (multi-user) or "owner" (single/shared)
LIB_NAMES=()
LIB_DESTS=()
LIB_TARGETS=()
SHARED_INCLUDED=false

if [[ "$EXTERNAL_LIBRARIES_COUNT" -eq 1 ]]; then
  LIB_NAMES+=("$SINGLE_LIB_NAME")
  LIB_DESTS+=("${SINGLE_DEST%/}/")
  LIB_TARGETS+=("owner")
else
  for i in $(seq 1 "$EXTERNAL_LIBRARIES_COUNT"); do
    var="USER_${i}_LIB_NAME"; LIB_NAMES+=("${!var}")
    var="USER_${i}_DEST";    dest_val="${!var}"; LIB_DESTS+=("${dest_val%/}/")
    var="USER_${i}_LABEL";   LIB_TARGETS+=("label:${!var}")
  done
  if [[ "$ENABLE_SHARED" == true ]]; then
    LIB_NAMES+=("$LIBRARY_NAME_SHARED")
    LIB_DESTS+=("${DEST_SHARED%/}/")
    LIB_TARGETS+=("owner")
    SHARED_INCLUDED=true
  fi
fi

# --- Apply --library filter ---
if [[ -n "$LIB_FILTER" ]]; then
  FOUND=false
  FILTERED_NAMES=()
  FILTERED_DESTS=()
  FILTERED_TARGETS=()
  FILTERED_SHARED=false
  for i in "${!LIB_NAMES[@]}"; do
    if [[ "${LIB_NAMES[$i]}" == "$LIB_FILTER" ]]; then
      FILTERED_NAMES+=("${LIB_NAMES[$i]}")
      FILTERED_DESTS+=("${LIB_DESTS[$i]}")
      FILTERED_TARGETS+=("${LIB_TARGETS[$i]}")
      if [[ "$SHARED_INCLUDED" == true ]] && [[ "${LIB_NAMES[$i]}" == "$LIBRARY_NAME_SHARED" ]]; then
        FILTERED_SHARED=true
      fi
      FOUND=true
    fi
  done
  if [[ "$FOUND" != true ]]; then
    echo "ERROR: Library '$LIB_FILTER' not found in configured external libraries." >&2
    echo "       Configured: ${LIB_NAMES[*]}" >&2
    exit 1
  fi
  LIB_NAMES=("${FILTERED_NAMES[@]}")
  LIB_DESTS=("${FILTERED_DESTS[@]}")
  LIB_TARGETS=("${FILTERED_TARGETS[@]}")
  SHARED_INCLUDED="$FILTERED_SHARED"
fi

# --- Resolve library UUIDs ---
LIB_IDS=()
for i in "${!LIB_NAMES[@]}"; do
  if ! resolved_id=$(psql -At -v ON_ERROR_STOP=1 -v lib_name="${LIB_NAMES[$i]}" <<'EOF'
SELECT id FROM library WHERE name = :'lib_name' AND "deletedAt" IS NULL;
EOF
  ); then
    echo "ERROR: Failed to query database. Check PGUSER, PGPASSWORD and POSTGRES_CONTAINER in .env." >&2
    exit 1
  fi
  if [[ -z "$resolved_id" ]]; then
    echo "ERROR: Library '${LIB_NAMES[$i]}' not found. Create it in Immich first." >&2
    exit 1
  fi
  LIB_IDS+=("$resolved_id")
done

# Build PostgreSQL UUID array literal for ANY(...)
lib_ids_csv=""
for uuid in "${LIB_IDS[@]}"; do
  lib_ids_csv="${lib_ids_csv}${uuid},"
done
lib_ids_csv="{${lib_ids_csv%,}}"

# --- Warn if shared library is included ---
if [[ "$SHARED_INCLUDED" == true ]]; then
  log "WARN: Shared library included. ownerId stays as UserShared ($OWNER_SHARED) after reverse."
fi

# --- Count-only dry-run ---
if [[ "$DRY_RUN" == true && "$FULL" != true ]]; then
  if ! COUNT=$(psql -At -v ON_ERROR_STOP=1 -v lib_ids="$lib_ids_csv" <<'EOF'
SELECT COUNT(*) FROM asset a
WHERE a."deletedAt" IS NULL
  AND a."isExternal" = TRUE
  AND a."libraryId" = ANY(:'lib_ids'::uuid[]);
EOF
  ); then
    echo "ERROR: Failed to query database. Check PGUSER, PGPASSWORD and POSTGRES_CONTAINER in .env." >&2
    exit 1
  fi
  log "Files to relocate (reverse): $COUNT"
  exit 0
fi

# --- Startup log ---
log "=== Immich Relocator (reverse) ==="
log "Mode:        $([[ "$DRY_RUN" == true ]] && echo DRY-RUN || echo APPLY)"
log "Source:      $SRC_DIR"
for i in "${!LIB_NAMES[@]}"; do
  log "$(printf '%-12s' "${LIB_NAMES[$i]}:") ${LIB_DESTS[$i]} (${LIB_IDS[$i]}) -> ${LIB_TARGETS[$i]}"
done

# --- Counters ---
TOTAL=0
MOVED=0
SKIPPED_NOT_ON_DISK=0
SKIPPED_DEST_EXISTS=0
SKIPPED_CONSTRAINT=0
SKIPPED_NO_MATCH=0
SKIPPED_PATH=0
FAILED=0
PROCESSED=0

# --- Bulk query: ownerId|libraryId|originalPath (originalPath LAST, may contain |) ---
if ! FILES_TO_RELOCATE=$(psql -At -v ON_ERROR_STOP=1 -v lib_ids="$lib_ids_csv" <<'EOF'
SELECT a."ownerId", a."libraryId", a."originalPath"
FROM asset a
WHERE a."deletedAt" IS NULL
  AND a."isExternal" = TRUE
  AND a."libraryId" = ANY(:'lib_ids'::uuid[]);
EOF
); then
  echo "ERROR: Failed to query assets from database. Check PGUSER, PGPASSWORD and POSTGRES_CONTAINER in .env." >&2
  exit 1
fi

# --- Main loop ---
while IFS= read -r line; do
  [[ -z "$line" ]] && continue

  # Enforce --limit inside the loop (no SIGPIPE from head)
  if [[ "$LIMIT" -gt 0 ]] && [[ "$PROCESSED" -ge "$LIMIT" ]]; then
    break
  fi
  PROCESSED=$((PROCESSED + 1))
  TOTAL=$((TOTAL + 1))

  # Parse: ownerId|libraryId|originalPath — originalPath is last and may contain |
  owner_id="${line%%|*}"
  rest="${line#*|}"
  lib_id="${rest%%|*}"
  file="${rest#*|}"
  file="${file//$'\r'/}"

  orig_name="${file##*/}"

  # Find library config for this libraryId
  ext_dest=""
  target=""
  for i in "${!LIB_IDS[@]}"; do
    if [[ "${LIB_IDS[$i]}" == "$lib_id" ]]; then
      ext_dest="${LIB_DESTS[$i]}"
      target="${LIB_TARGETS[$i]}"
      break
    fi
  done
  if [[ -z "$ext_dest" ]]; then
    log "WARN: No configured library matches ID $lib_id — skipping: $file"
    SKIPPED_NO_MATCH=$((SKIPPED_NO_MATCH + 1))
    continue
  fi

  # Validate file is under the external library root
  if [[ "$file" != "$ext_dest"* ]]; then
    log "WARN: File outside external library root ($ext_dest) — skipping: $file"
    SKIPPED_PATH=$((SKIPPED_PATH + 1))
    continue
  fi

  rel_path="${file#"$ext_dest"}"

  # Path traversal guard: reject empty, absolute, or any .. segment
  if [[ -z "$rel_path" ]] || [[ "$rel_path" == /* ]] || [[ "/$rel_path/" == *"/../"* ]]; then
    log "WARN: Unsafe path (empty/absolute/traversal) — skipping: $file"
    SKIPPED_PATH=$((SKIPPED_PATH + 1))
    continue
  fi

  # Compute destination path
  if [[ "$target" == label:* ]]; then
    label="${target#label:}"
    new_path="${SRC_DIR}library/${label}/${rel_path}"
  else
    new_path="${SRC_DIR}library/${owner_id}/${rel_path}"
  fi

  # Confirm destination is under internal library/
  if [[ "$new_path" != "${SRC_DIR}library/"* ]]; then
    log "WARN: Destination outside internal library — skipping: $file"
    SKIPPED_PATH=$((SKIPPED_PATH + 1))
    continue
  fi

  if [[ ! -e "$file" ]]; then
    vlog "skip (not on disk): $file"
    SKIPPED_NOT_ON_DISK=$((SKIPPED_NOT_ON_DISK + 1))
    continue
  fi

  # Never overwrite existing destination
  if [[ -e "$new_path" ]]; then
    vlog "skip (destination exists): $orig_name"
    SKIPPED_DEST_EXISTS=$((SKIPPED_DEST_EXISTS + 1))
    continue
  fi

  if [[ "$DRY_RUN" == true ]]; then
    if [[ "$FULL" == true ]]; then
      log "would move: $file -> $new_path"
    else
      vlog "would move: $file -> $new_path"
    fi
    MOVED=$((MOVED + 1))
    continue
  fi

  mkdir -p "$(dirname "$new_path")"
  if ! mv -n -- "$file" "$new_path"; then
    log "FAIL move: $file -> $new_path"
    FAILED=$((FAILED + 1))
    continue
  fi
  if [[ -e "$file" ]]; then
    log "FAIL move (file still at source): $file -> $new_path"
    FAILED=$((FAILED + 1))
    continue
  fi

  # DB update: set internal path, isExternal=FALSE, libraryId=NULL.
  # ownerId and checksum are NOT touched.
  if ! rows=$(psql -At \
    -v ON_ERROR_STOP=1 \
    -v orig_path="$file" \
    -v new_path="$new_path" \
    -v lib_id="$lib_id" \
    <<'EOF'
WITH updated AS (
  UPDATE asset a SET
    "originalPath" = :'new_path',
    "isExternal"   = FALSE,
    "libraryId"    = NULL
  WHERE a."originalPath" = :'orig_path'
    AND a."deletedAt" IS NULL
    AND a."isExternal" = TRUE
    AND a."libraryId" = :'lib_id'::uuid
    AND NOT EXISTS (
      SELECT 1 FROM asset s
      WHERE s."ownerId"   = a."ownerId"
        AND s."libraryId" IS NULL
        AND s.checksum    = a.checksum
        AND s."deletedAt" IS NULL
    )
  RETURNING 1
)
SELECT COUNT(*) FROM updated;
EOF
  ); then
    log "FAIL DB (restoring): $orig_name"
    mv -- "$new_path" "$file" 2>/dev/null || log "WARN: could not restore $file after DB failure"
    FAILED=$((FAILED + 1))
    continue
  fi

  if [[ "$rows" == "1" ]]; then
    vlog "moved: $file -> $new_path"
    MOVED=$((MOVED + 1))
  else
    log "skip (constraint conflict, restoring): $orig_name"
    if mv -- "$new_path" "$file"; then
      SKIPPED_CONSTRAINT=$((SKIPPED_CONSTRAINT + 1))
    else
      log "WARN: could not restore $file — file stranded at $new_path"
      FAILED=$((FAILED + 1))
    fi
  fi

  if (( TOTAL % 500 == 0 )) && [[ "$VERBOSE" != true ]]; then
    log "progress: $TOTAL processed (moved=$MOVED)"
  fi
done <<< "$FILES_TO_RELOCATE"

# --- Summary ---
log ""
log "=== Summary (reverse) ==="
log "Total files seen:         $TOTAL"
if [[ "$DRY_RUN" == true ]]; then
  log "Would move (dry-run):     $MOVED"
else
  log "Moved + DB updated:       $MOVED"
fi
log "Skipped (not on disk):    $SKIPPED_NOT_ON_DISK"
log "Skipped (dest exists):    $SKIPPED_DEST_EXISTS"
log "Skipped (DB constraint):  $SKIPPED_CONSTRAINT"
log "Skipped (no lib match):   $SKIPPED_NO_MATCH"
log "Skipped (unsafe path):    $SKIPPED_PATH"
log "Failed:                   $FAILED"

if [[ "$DRY_RUN" == true ]]; then
  log ""
  log "DRY-RUN: no changes made. Run without --dry-run to apply."
fi

if [[ "$FAILED" -gt 0 ]]; then
  exit 1
fi
