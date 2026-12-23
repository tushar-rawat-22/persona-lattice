#!/usr/bin/env bash
# Isolated loopback verifier regression. No real network listeners or host commands.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="$ROOT/deploy/linux/verify-host.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

# Exercise the exact production port-listener loop, not a reimplementation.
python3 - "$SOURCE" "$TMP/verify-loopback.sh" <<'PY'
import pathlib
import sys

source = pathlib.Path(sys.argv[1]).read_text()
start_marker = "for port in 13000 18000; do\n"
end_marker = "\nprintf '%s\\n' \\\n  \"PersonaLattice Linux host verification passed.\""
if source.count(start_marker) != 1 or source.count(end_marker) != 1:
    raise SystemExit("production loopback verifier contract changed")
start = source.index(start_marker)
end = source.index(end_marker, start)
harness = (
    "#!/usr/bin/env bash\nset -euo pipefail\n"
    'fail() { printf "DENY: %s\\n" "$1" >&2; exit 1; }\n'
    + source[start:end] + "\n"
)
pathlib.Path(sys.argv[2]).write_text(harness)
PY
bash -n "$TMP/verify-loopback.sh"

cat > "$TMP/bin/ss" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == -H && "$2" == -ltn && "$3" == "sport = :"* ]] || exit 99
port="${3##*:}"
case "${MOCK_SS_MODE:-loopback}" in
  loopback)
    printf 'LISTEN 0 128 127.0.0.1:%s 0.0.0.0:*\n' "$port" ;;
  partial-failure)
    # ss can emit a plausible partial listing before returning an error.
    printf 'LISTEN 0 128 127.0.0.1:%s 0.0.0.0:*\n' "$port"
    exit 74 ;;
  wildcard)
    printf 'LISTEN 0 128 0.0.0.0:%s 0.0.0.0:*\n' "$port" ;;
  missing) : ;;
  *) exit 99 ;;
esac
STUB
chmod +x "$TMP/bin/ss"

# A successful socket enumeration is insufficient if its parser fails.
# Simulate a parser that prints plausible loopback output and then errors.
cat > "$TMP/bin/awk" <<'STUB'
#!/usr/bin/env bash
if [[ "${MOCK_AWK_MODE:-normal}" == parser-failure ]]; then
  printf '127.0.0.1:13000\n'
  exit 74
fi
exec /usr/bin/awk "$@"
STUB
chmod +x "$TMP/bin/awk"
export PATH="$TMP/bin:$PATH"

run_case() {
  local name="$1" expected="$2" rc=0
  if [[ "$name" == parser-failure ]]; then
    export MOCK_SS_MODE=loopback MOCK_AWK_MODE=parser-failure
  else
    export MOCK_SS_MODE="$name" MOCK_AWK_MODE=normal
  fi
  bash "$TMP/verify-loopback.sh" >"$TMP/stdout" 2>"$TMP/stderr" || rc=$?
  if [[ "$expected" == allow ]]; then
    [[ "$rc" -eq 0 ]] || {
      echo "FAIL $name rejected valid loopback listeners (rc=$rc)" >&2
      cat "$TMP/stderr" >&2
      exit 1
    }
  else
    [[ "$rc" -ne 0 ]] || {
      echo "FAIL $name accepted incomplete or unsafe listener evidence (rc=$rc)" >&2
      exit 1
    }
  fi
  echo "PASS $name"
}

run_case loopback allow
run_case wildcard deny
run_case missing deny
run_case partial-failure deny
run_case parser-failure deny
echo "PASS Linux host loopback verification mocks."

# Run the complete production verifier with host commands mocked. In
# particular, a successful curl process is not evidence of HTTP 200.
cat > "$TMP/bin/readlink" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == "-f /opt/persona-lattice/current" ]] || exit 99
printf '/synthetic/persona-lattice-release\n'
STUB
cat > "$TMP/bin/git" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == "-C /synthetic/persona-lattice-release rev-parse HEAD" ]] || exit 99
printf '%s\n' "$MOCK_RELEASE_SHA"
STUB
cat > "$TMP/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == "is-active --quiet persona-lattice.service" ]] || exit 99
STUB
cat > "$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Match the precise command contract, including disabling curlrc and proxies.
[[ "$#" -eq 13 && "$1" == --disable && "$2" == --noproxy && "$3" == '*' &&
  "$4" == --silent && "$5" == --show-error && "$6" == --fail &&
  "$7" == --max-time && "$8" == 5 && "$9" == --output &&
  "${10}" == /dev/null && "${11}" == --write-out &&
  "${12}" == '%{http_code}' ]] || exit 99
case "${13}" in
  http://127.0.0.1:18000/health) endpoint=api ;;
  http://127.0.0.1:13000/api/health) endpoint=web ;;
  *) exit 99 ;;
esac
printf '%s\n' "$endpoint" >> "$MOCK_HEALTH_LOG"
case "${MOCK_HEALTH_MODE}:$endpoint" in
  api-redirect:api|web-redirect:web) printf 302 ;;
  api-no-content:api) printf 204 ;;
  web-failure:web) printf 503; exit 22 ;;
  api-transport-error:api) printf 000; exit 7 ;;
  *) printf 200 ;;
esac
STUB
chmod +x "$TMP/bin/readlink" "$TMP/bin/git" "$TMP/bin/systemctl" "$TMP/bin/curl"
export MOCK_RELEASE_SHA=0123456789abcdef0123456789abcdef01234567
export MOCK_SS_MODE=loopback MOCK_AWK_MODE=normal MOCK_HEALTH_LOG="$TMP/health.log"

run_health_case() {
  local mode="$1" expected="$2" rc=0
  export MOCK_HEALTH_MODE="$mode"
  : > "$MOCK_HEALTH_LOG"
  bash "$SOURCE" "$MOCK_RELEASE_SHA" >"$TMP/stdout" 2>"$TMP/stderr" || rc=$?
  if [[ "$expected" == allow ]]; then
    [[ "$rc" -eq 0 && "$(cat "$MOCK_HEALTH_LOG")" == $'api\nweb' ]] || {
      echo "FAIL $mode did not verify both direct HTTP 200 endpoints" >&2
      cat "$TMP/stderr" >&2
      exit 1
    }
    grep -Fq "PersonaLattice Linux host verification passed." "$TMP/stdout"
  else
    [[ "$rc" -ne 0 ]] || {
      echo "FAIL $mode accepted invalid health evidence" >&2
      exit 1
    }
    ! grep -Fq "PersonaLattice Linux host verification passed." "$TMP/stdout"
    grep -Fq "health" "$TMP/stderr"
  fi
  echo "PASS $mode"
}
run_health_case healthy allow
run_health_case api-redirect deny
run_health_case web-redirect deny
run_health_case api-no-content deny
run_health_case web-failure deny
run_health_case api-transport-error deny
echo "PASS Linux host direct HTTP health verification mocks."
