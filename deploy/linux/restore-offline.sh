#!/usr/bin/env bash
set -euo pipefail

BACKUP_PATH="${1:-}"
BACKUP_ROOT="/var/lib/persona-lattice/backups"
[[ -n "$BACKUP_PATH" ]] || {
  printf 'usage: sudo -u personalattice bash deploy/linux/restore-offline.sh BACKUP.sqlite3\n' >&2
  exit 2
}

fail() {
  printf 'restore refused: %s\n' "$1" >&2
  exit 1
}

for command in dirname id readlink stat systemctl; do
  command -v "$command" >/dev/null 2>&1 || fail "required command '$command' is unavailable"
done

# The Linux wrapper has narrower authority than the portable restore helper:
# it may restore only an owner-only backup produced inside the dedicated host
# backup root. Reject alternate paths and symlinks before querying or stopping
# service state so an operator typo cannot select an ungoverned data source.
[[ -d "$BACKUP_ROOT" && ! -L "$BACKUP_ROOT" ]] \
  || fail "backup root is missing or is not a regular directory"
[[ "$(readlink -f -- "$BACKUP_ROOT")" == "$BACKUP_ROOT" ]] \
  || fail "backup root does not resolve to its configured path"
[[ "$(stat -c '%u' "$BACKUP_ROOT")" == "${EUID:-$(id -u)}" ]] \
  || fail "backup root is not owned by the restore operator"
[[ "$(stat -c '%a' "$BACKUP_ROOT")" == "700" ]] \
  || fail "backup root must be owner-only (mode 700)"

[[ "$BACKUP_PATH" == /* ]] || fail "backup path must be absolute"
[[ -f "$BACKUP_PATH" && ! -L "$BACKUP_PATH" ]] \
  || fail "backup must be a regular non-symlink file"
EVIDENCE_PATH="$BACKUP_PATH.env"
[[ -f "$EVIDENCE_PATH" && ! -L "$EVIDENCE_PATH" ]] \
  || fail "backup evidence must be a regular non-symlink file"
CANONICAL_BACKUP="$(readlink -f -- "$BACKUP_PATH")" \
  || fail "backup path could not be resolved"
CANONICAL_EVIDENCE="$(readlink -f -- "$EVIDENCE_PATH")" \
  || fail "backup evidence path could not be resolved"
[[ "$(dirname "$CANONICAL_BACKUP")" == "$BACKUP_ROOT" \
   && "$CANONICAL_EVIDENCE" == "$CANONICAL_BACKUP.env" ]] \
  || fail "backup and evidence must be direct children of the configured backup root"
for retained_file in "$CANONICAL_BACKUP" "$CANONICAL_EVIDENCE"; do
  [[ "$(stat -c '%u' "$retained_file")" == "${EUID:-$(id -u)}" ]] \
    || fail "backup and evidence must be owned by the restore operator"
  case "$(stat -c '%a' "$retained_file")" in
    600|400) ;;
    *) fail "backup and evidence must be owner-only (mode 600 or 400)" ;;
  esac
done

ROOT="$(readlink -f /opt/persona-lattice/current)"
export PERSONALATTICE_PRODUCTION_ENV_FILE=/etc/persona-lattice/production.env
export PERSONALATTICE_BACKUP_DIR="$BACKUP_ROOT"

# `is-active` returns 3 for an inactive service. Any other status, including
# active (0) or command/manager errors, must fail closed before restore.
IS_ACTIVE_EXIT=0
systemctl is-active --quiet persona-lattice.service 2>/dev/null || IS_ACTIVE_EXIT=$?
if [[ "$IS_ACTIVE_EXIT" -ne 3 ]]; then
  printf 'restore refused: service must be inactive (is-active exit %s; expected 3)\n' "$IS_ACTIVE_EXIT" >&2
  exit 1
fi

if ! LOAD_STATE="$(systemctl show --property=LoadState --value persona-lattice.service 2>/dev/null)"; then
  printf 'restore refused: cannot establish service load state\n' >&2
  exit 1
fi
if ! ACTIVE_STATE="$(systemctl show --property=ActiveState --value persona-lattice.service 2>/dev/null)"; then
  printf 'restore refused: cannot establish service activity state\n' >&2
  exit 1
fi
if [[ "$LOAD_STATE" != "loaded" || "$ACTIVE_STATE" != "inactive" ]]; then
  printf 'restore refused: persona-lattice.service must be loaded and inactive before restoring retained state\n' >&2
  exit 1
fi

exec bash "$ROOT/scripts/live_beta_restore.sh" "$CANONICAL_BACKUP" --confirm-offline
