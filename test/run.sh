#!/usr/bin/env bash
# Runs scripts/flag.sh against test/mock_server.py and asserts outputs and
# error handling. Needs bash, curl, jq and python3.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
MOCK_PID=""
cleanup() {
  [ -z "$MOCK_PID" ] || kill "$MOCK_PID" 2>/dev/null || true
  wait "$MOCK_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

export MOCK_PORT_FILE="$TMP/port" MOCK_RECORD_FILE="$TMP/record.json"
python3 "$ROOT/test/mock_server.py" &
MOCK_PID=$!
for _ in $(seq 1 50); do [ -s "$MOCK_PORT_FILE" ] && break; sleep 0.1; done
[ -s "$MOCK_PORT_FILE" ] || { echo "mock server did not start"; exit 1; }
API="http://127.0.0.1:$(cat "$MOCK_PORT_FILE")"

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi
}
contains() { # contains <description> <needle> <haystack>
  case "$3" in *"$2"*) ok "$1" ;; *) bad "$1 (missing '$2' in: $3)" ;; esac
}
rec() { jq -r "$1" "$MOCK_RECORD_FILE"; }

# The mock reads MOCK_EXPECTED_PATCH from its own environment, so each case
# restarts it with the patch the case expects (empty: do not check the body).
restart_mock() {
  kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null
  rm -f "$MOCK_PORT_FILE"
  if [ -n "$1" ]; then MOCK_EXPECTED_PATCH="$1" python3 "$ROOT/test/mock_server.py" &
  else env -u MOCK_EXPECTED_PATCH python3 "$ROOT/test/mock_server.py" & fi
  MOCK_PID=$!
  for _ in $(seq 1 50); do [ -s "$MOCK_PORT_FILE" ] && break; sleep 0.1; done
  API="http://127.0.0.1:$(cat "$MOCK_PORT_FILE")"
}

# run_action VAR=value...   Runs the script with a clean environment. Sets OUT, RC, GHO.
run_action() {
  rm -f "$MOCK_RECORD_FILE"; : > "$TMP/gho"
  OUT="$(env -i PATH="$PATH" HOME="$TMP" GITHUB_OUTPUT="$TMP/gho" \
    RF_TOKEN="${TOKEN-rf_test_token}" RF_API_URL="$API" "$@" \
    bash "$ROOT/scripts/flag.sh" 2>&1)"
  RC=$?
  GHO="$(cat "$TMP/gho")"
}
out_of() { printf '%s\n' "$GHO" | sed -n "s/^$1=//p"; }

case_start() { echo "$1"; restart_mock "$2"; }

case_start "success: enable with a percentage" '{"enabled":true,"trafficPercentage":50}'
run_action RF_FLAG=ok-flag RF_ENABLED=true RF_PERCENTAGE=50
check "exit code" 0 "$RC"
check "method" PATCH "$(rec .method)"
check "path" /api/v1/flags/ok-flag "$(rec .path)"
check "bearer header accepted" true "$(rec .auth_ok)"
check "body matched merge patch" true "$(rec .body_ok)"
check "output enabled" true "$(out_of enabled)"
check "output trafficPercentage" 50 "$(out_of trafficPercentage)"
check "output changed" true "$(out_of changed)"
contains "token is masked" "::add-mask::rf_test_token" "$OUT"
stripped="$(printf '%s\n' "$OUT" | grep -v '^::add-mask::' || true)"
case "$stripped" in *rf_test_token*) bad "token echoed outside the mask command" ;; *) ok "token never echoed" ;; esac

case_start "absent inputs are not sent (enabled only)" '{"enabled":false}'
run_action RF_FLAG=ok-flag RF_ENABLED=FALSE
check "exit code" 0 "$RC"
check "body only has enabled" true "$(rec .body_ok)"
check "output enabled" false "$(out_of enabled)"

case_start "env is sent as a query parameter" '{"trafficPercentage":0}'
run_action RF_FLAG=group-flag RF_ENV=staging RF_PERCENTAGE=0
check "exit code" 0 "$RC"
check "env query" staging "$(rec .query.env)"
check "output trafficPercentage" 0 "$(out_of trafficPercentage)"

case_start "cohorts: newline and comma separated" '{"cohorts":["alpha","beta","gamma"]}'
run_action RF_FLAG=ok-flag RF_COHORTS=$'alpha\n beta , gamma\n\n'
check "exit code" 0 "$RC"
check "body matched" true "$(rec .body_ok)"

case_start "cohorts: explicit empty string clears" '{"cohorts":[]}'
run_action RF_FLAG=ok-flag RF_COHORTS=
check "exit code" 0 "$RC"
check "body matched" true "$(rec .body_ok)"

case_start "cohorts: the unset sentinel means not given (read mode)" ""
run_action RF_FLAG=ok-flag RF_COHORTS=__rocketflag_unset__
check "exit code" 0 "$RC"
check "method is GET" GET "$(rec .method)"

case_start "noop: changed=false" '{"enabled":true}'
run_action RF_FLAG=noop-flag RF_ENABLED=true
check "exit code" 0 "$RC"
check "output changed" false "$(out_of changed)"

case_start "read mode: GET with no state inputs" ""
run_action RF_FLAG=ok-flag
check "exit code" 0 "$RC"
check "method" GET "$(rec .method)"
check "no body sent" "" "$(rec .body)"
check "output enabled" true "$(out_of enabled)"
check "output trafficPercentage" 25 "$(out_of trafficPercentage)"
check "output changed" false "$(out_of changed)"

case_start "unknown key: 400 prints the envelope" ""
run_action RF_FLAG=bad-key RF_ENABLED=true
check "exit code" 1 "$RC"
contains "error annotation" '::error::Invalid request: unknown field "enable"' "$OUT"
contains "docs link" "(https://docs.rocketflag.app/api/management#patch)" "$OUT"

case_start "body mismatch is caught by the mock" '{"enabled":false}'
run_action RF_FLAG=ok-flag RF_ENABLED=true
check "exit code" 1 "$RC"
check "mock saw a mismatch" false "$(rec .body_ok)"

case_start "401: wrong token" ""
TOKEN=rf_wrong_token run_action RF_FLAG=ok-flag RF_ENABLED=true
check "exit code" 1 "$RC"
contains "error annotation" "::error::Unauthorised: The API token is missing, invalid, revoked or expired (https://docs.rocketflag.app/api/management#auth)" "$OUT"
stripped="$(printf '%s\n' "$OUT" | grep -v '^::add-mask::' || true)"
case "$stripped" in *rf_wrong_token*) bad "wrong token echoed" ;; *) ok "token never echoed on failure" ;; esac

case_start "404: unknown flag" ""
run_action RF_FLAG=missing RF_ENABLED=true
check "exit code" 1 "$RC"
contains "error annotation" "::error::Not found: No flag with that id" "$OUT"

case_start "402: write-locked organisation" ""
run_action RF_FLAG=locked RF_ENABLED=true
check "exit code" 1 "$RC"
contains "error annotation" "::error::Payment required" "$OUT"

case_start "non-JSON error body falls back to the status" ""
run_action RF_FLAG=html-error RF_ENABLED=true
check "exit code" 1 "$RC"
contains "error annotation" "::error::HTTP 502" "$OUT"

case_start "group flag without env (PATCH): API 400 surfaced" ""
run_action RF_FLAG=group-flag RF_ENABLED=true
check "exit code" 1 "$RC"
contains "error annotation" "add ?env=<name>" "$OUT"

case_start "group flag without env (read): asks for env" ""
run_action RF_FLAG=group-flag
check "exit code" 1 "$RC"
contains "asks for env" "Set the env input to one of: production, staging" "$OUT"

case_start "group flag with env (read)" ""
run_action RF_FLAG=group-flag RF_ENV=production
check "exit code" 0 "$RC"
check "env query" production "$(rec .query.env)"
check "output enabled" true "$(out_of enabled)"

echo "input validation"
run_action RF_FLAG=ok-flag RF_PERCENTAGE=101
check "percentage 101 rejected" 1 "$RC"
contains "percentage message" "between 0 and 100" "$OUT"
run_action RF_FLAG=ok-flag RF_PERCENTAGE=-1
check "percentage -1 rejected" 1 "$RC"
run_action RF_FLAG=ok-flag RF_PERCENTAGE=12.5
check "percentage 12.5 rejected" 1 "$RC"
run_action RF_FLAG=ok-flag RF_PERCENTAGE=abc
check "percentage abc rejected" 1 "$RC"
run_action RF_FLAG=ok-flag RF_ENABLED=yes
check "enabled yes rejected" 1 "$RC"
contains "enabled message" '"true" or "false"' "$OUT"
run_action RF_FLAG=
check "empty flag rejected" 1 "$RC"
run_action RF_FLAG=..
check "dot-dot flag rejected" 1 "$RC"
run_action RF_FLAG=a/b
check "slash in flag rejected" 1 "$RC"
run_action RF_FLAG=ok-flag RF_API_URL=http://evil.example.com
check "insecure external http api-url rejected" 1 "$RC"
TOKEN="" run_action RF_FLAG=ok-flag
check "empty token rejected" 1 "$RC"
TOKEN=$'rf_bad\ntoken' run_action RF_FLAG=ok-flag
check "newline in token rejected" 1 "$RC"
check "no request made for invalid input" "" "$(rec .method 2>/dev/null)"

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
