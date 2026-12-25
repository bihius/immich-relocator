#!/usr/bin/env bash
set -euo pipefail

APP_DIR="${RELOCATOR_APP_DIR:-/app}"
ENV_LOADED=false

load_env() {
  if [[ "$ENV_LOADED" == true ]]; then
    return 0
  fi
  ENV_LOADED=true
  if [[ -f "$APP_DIR/.env" ]]; then
    # shellcheck disable=SC1090
    source "$APP_DIR/.env"
  fi
}

ensure_symlink() {
  load_env
  if [[ -z "${SRC_DIR:-}" || -z "${UPLOAD_MOUNT:-}" ]]; then
    return 0
  fi

  local symlink_path="${SRC_DIR%/}"
  if [[ -L "$symlink_path" ]]; then
    local target
    target="$(readlink "$symlink_path")"
    if [[ "$target" != "${UPLOAD_MOUNT%/}" && "$target" != "$UPLOAD_MOUNT" ]]; then
      printf 'WARNING: %s points to %s instead of %s; leaving it unchanged.\n' \
        "$symlink_path" "$target" "$UPLOAD_MOUNT" >&2
    fi
    return 0
  fi

  if [[ -e "$symlink_path" ]]; then
    printf 'ERROR: %s exists and is not a symlink; refusing to overwrite it.\n' "$symlink_path" >&2
    exit 1
  fi

  mkdir -p "$(dirname "$symlink_path")"
  ln -s "$UPLOAD_MOUNT" "$symlink_path"
}

if [[ $# -eq 0 ]]; then
  load_env
  if [[ -n "${CRON_SCHEDULE:-}" ]]; then
    if [[ "$CRON_SCHEDULE" == *';'* || "$CRON_SCHEDULE" == *$'\n'* || "$CRON_SCHEDULE" == *$'\r'* ]]; then
      printf 'ERROR: invalid CRON_SCHEDULE %s; expected exactly five whitespace-separated fields.\n' "$CRON_SCHEDULE" >&2
      exit 1
    fi
    if [[ ! "$CRON_SCHEDULE" =~ ^[^[:space:]]+([[:space:]]+[^[:space:]]+){4}$ ]]; then
      printf 'ERROR: invalid CRON_SCHEDULE %s; expected exactly five whitespace-separated fields.\n' "$CRON_SCHEDULE" >&2
      exit 1
    fi

    ensure_symlink

    CRONTAB_FILE="${CRONTAB_FILE:-/etc/crontabs/root}"
    LOG_FILE="${LOG_FILE:-/proc/1/fd/1}"
    mkdir -p "$(dirname "$CRONTAB_FILE")"
    printf '%s %s/relocator.sh >> %s 2>&1\n' "$CRON_SCHEDULE" "$APP_DIR" "$LOG_FILE" > "$CRONTAB_FILE"
    printf 'CRON_SCHEDULE=%s; starting crond.\n' "$CRON_SCHEDULE"
    exec crond -f -l 2
  fi
fi

if [[ "${1:-}" != "--help" ]]; then
  ensure_symlink
fi

exec "$APP_DIR/relocator.sh" "$@"
