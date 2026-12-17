#!/usr/bin/env bash
# Mocked systemd state regression. Never accesses a real retained database.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WRAPPER_SOURCE="$ROOT/deploy/linux/restore-offline.sh"
[[ -f "$WRAPPER_SOURCE" ]] || { echo "missing Linux restore wrapper" >&2; exit 2; }
TMP="$(mktemp -d)"
TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/release/scripts" "$TMP/backups"
chmod 700 "$TMP/backups"
WRAPPER="$TMP/restore-offline.sh"
sed "s|BACKUP_ROOT=\"/var/lib/persona-lattice/backups\"|BACKUP_ROOT=\"$TMP/backups\"|" \
  "$WRAPPER_SOURCE" > "$WRAPPER"
cat > "$TMP/bin/readlink" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == '-f' ]] || exit 9
if [[ "${3:-}" == '/opt/persona-lattice/current' || "${2:-}" == '/opt/persona-lattice/current' ]]; then
  printf '%s\n' "$TEST_RELEASE_ROOT"
  exit 0
fi
path="${3:-${2:-}}"
python3 - "$path" <<'PY'
import os, sys
print(os.path.realpath(sys.argv[1]))
PY
STUB
cat > "$TMP/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  is-active) exit "${TEST_IS_ACTIVE_EXIT:-3}" ;;
  show)
    [[ "${TEST_SYSTEMCTL_UNAVAILABLE:-0}" == 0 ]] || exit 127
    case "$2" in
      --property=LoadState)
        [[ "${TEST_LOAD_EXIT:-0}" == 0 ]] || exit "$TEST_LOAD_EXIT"
        printf '%s\n' "${TEST_LOAD_STATE:-loaded}" ;;
      --property=ActiveState)
        [[ "${TEST_ACTIVITY_EXIT:-0}" == 0 ]] || exit "$TEST_ACTIVITY_EXIT"
        printf '%s\n' "${TEST_ACTIVE_STATE:-inactive}" ;;
      *) exit 8 ;;
    esac ;;
  *) exit 7 ;;
esac
STUB
cat > "$TMP/bin/stat" <<'STUB'
#!/usr/bin/env bash
if /usr/bin/stat -c "$2" "$3" >/dev/null 2>&1; then
  exec /usr/bin/stat -c "$2" "$3"
fi
case "$2" in
  %u) exec /usr/bin/stat -f '%u' "$3" ;;
  %a) exec /usr/bin/stat -f '%Lp' "$3" ;;
  *) exit 8 ;;
esac
STUB
cat > "$TMP/release/scripts/live_beta_restore.sh" <<'STUB'
#!/usr/bin/env bash
[[ $# -eq 2 && "$1" == "$TEST_REQUESTED_BACKUP" && "$2" == '--confirm-offline' ]] || exit 7
printf 'entered\n' >> "$TEST_RESTORE_SENTINEL"
STUB
chmod +x "$TMP/bin/readlink" "$TMP/bin/stat" "$TMP/bin/systemctl" "$TMP/release/scripts/live_beta_restore.sh"
export PATH="$TMP/bin:$PATH"
export TEST_RELEASE_ROOT="$TMP/release" TEST_RESTORE_SENTINEL="$TMP/restore.log"
export TEST_FAKE_BACKUP="$TMP/backups/fake-backup.sqlite3"
export TEST_REQUESTED_BACKUP="$TEST_FAKE_BACKUP"
printf 'synthetic backup only\n' > "$TEST_FAKE_BACKUP"
printf 'synthetic evidence only\n' > "$TEST_FAKE_BACKUP.env"
chmod 600 "$TEST_FAKE_BACKUP" "$TEST_FAKE_BACKUP.env"
run_case() {
  local name="$1" allow="$2" load="$3" active="$4" isactive="$5" loadexit="$6" activeexit="$7" unavailable="$8"
  export TEST_LOAD_STATE="$load" TEST_ACTIVE_STATE="$active" TEST_IS_ACTIVE_EXIT="$isactive"
  export TEST_LOAD_EXIT="$loadexit" TEST_ACTIVITY_EXIT="$activeexit" TEST_SYSTEMCTL_UNAVAILABLE="$unavailable"
  rm -f "$TEST_RESTORE_SENTINEL"
  local rc=0
  bash "$WRAPPER" "$TEST_FAKE_BACKUP" >"$TMP/stdout" 2>"$TMP/stderr" || rc=$?
  if [[ "$allow" == yes ]]; then
    [[ "$rc" == 0 && -f "$TEST_RESTORE_SENTINEL" && "$(grep -c '^entered$' "$TEST_RESTORE_SENTINEL")" == 1 ]] || {
      printf 'FAIL %s expected single mocked restore (rc=%s)\n' "$name" "$rc" >&2
      cat "$TMP/stderr" >&2
      exit 1
    }
  else
    [[ "$rc" != 0 && ! -e "$TEST_RESTORE_SENTINEL" ]] || {
      printf 'FAIL %s rejected state entered restore (rc=%s)\n' "$name" "$rc" >&2; exit 1;
    }
  fi
  printf 'PASS %s\n' "$name"
}
run_case loaded-inactive yes loaded inactive 3 0 0 0
run_case loaded-active no loaded active 0 0 0 0
run_case loaded-failed no loaded failed 3 0 0 0
run_case loaded-activating no loaded activating 3 0 0 0
run_case loaded-deactivating no loaded deactivating 3 0 0 0
run_case loaded-reloading no loaded reloading 3 0 0 0
run_case loaded-unknown no loaded unknown 3 0 0 0
run_case missing-inactive no not-found inactive 3 0 0 0
run_case masked-inactive no masked inactive 3 0 0 0
run_case load-query-error no loaded inactive 3 1 0 0
run_case activity-query-error no loaded inactive 3 0 1 0
run_case systemd-unavailable no loaded inactive 3 0 0 1
run_case active-status-conflict no loaded inactive 0 0 0 0
run_case unexpected-is-active-1 no loaded inactive 1 0 0 0
run_case unexpected-is-active-2 no loaded inactive 2 0 0 0
run_case unexpected-is-active-4 no loaded inactive 4 0 0 0
run_case unexpected-is-active-5 no loaded inactive 5 0 0 0
run_case unexpected-is-active-127 no loaded inactive 127 0 0 0

# A Linux restore is authorized only from the dedicated owner-only backup
# directory. An otherwise valid-looking path outside that boundary must never
# reach the restore implementation.
OUTSIDE_BACKUP="$TMP/outside.sqlite3"
printf 'synthetic outside backup only\n' > "$OUTSIDE_BACKUP"
printf 'synthetic outside evidence only\n' > "$OUTSIDE_BACKUP.env"
chmod 600 "$OUTSIDE_BACKUP" "$OUTSIDE_BACKUP.env"
TEST_REQUESTED_BACKUP="$OUTSIDE_BACKUP"
export TEST_REQUESTED_BACKUP
export TEST_LOAD_STATE=loaded TEST_ACTIVE_STATE=inactive TEST_IS_ACTIVE_EXIT=3
export TEST_LOAD_EXIT=0 TEST_ACTIVITY_EXIT=0 TEST_SYSTEMCTL_UNAVAILABLE=0
rm -f "$TEST_RESTORE_SENTINEL"
if bash "$WRAPPER" "$OUTSIDE_BACKUP" >"$TMP/stdout" 2>"$TMP/stderr"; then
  echo 'FAIL outside-backup path entered restore implementation' >&2
  exit 1
fi
[[ ! -e "$TEST_RESTORE_SENTINEL" ]] || {
  echo 'FAIL outside-backup path mutated restore sentinel' >&2
  exit 1
}
echo 'PASS outside-backup path rejected before restore'

LINKED_BACKUP="$TMP/backups/linked.sqlite3"
ln -s "$OUTSIDE_BACKUP" "$LINKED_BACKUP"
ln -s "$OUTSIDE_BACKUP.env" "$LINKED_BACKUP.env"
TEST_REQUESTED_BACKUP="$LINKED_BACKUP"
export TEST_REQUESTED_BACKUP
rm -f "$TEST_RESTORE_SENTINEL"
if bash "$WRAPPER" "$LINKED_BACKUP" >"$TMP/stdout" 2>"$TMP/stderr"; then
  echo 'FAIL symlinked backup entered restore implementation' >&2
  exit 1
fi
[[ ! -e "$TEST_RESTORE_SENTINEL" ]] || {
  echo 'FAIL symlinked backup mutated restore sentinel' >&2
  exit 1
}
echo 'PASS symlinked backup rejected before restore'

TEST_REQUESTED_BACKUP="$TEST_FAKE_BACKUP"
export TEST_REQUESTED_BACKUP
chmod 755 "$TMP/backups"
rm -f "$TEST_RESTORE_SENTINEL"
if bash "$WRAPPER" "$TEST_FAKE_BACKUP" >"$TMP/stdout" 2>"$TMP/stderr"; then
  echo 'FAIL non-owner-only backup root entered restore implementation' >&2
  exit 1
fi
[[ ! -e "$TEST_RESTORE_SENTINEL" ]] || {
  echo 'FAIL non-owner-only backup root mutated restore sentinel' >&2
  exit 1
}
chmod 700 "$TMP/backups"
echo 'PASS non-owner-only backup root rejected before restore'

echo 'PASS 18/18 mocked service-state scenarios; no rejected restore entered.'
