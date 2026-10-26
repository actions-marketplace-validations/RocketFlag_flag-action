#!/usr/bin/env bash
# RocketFlag flag action logic. Reads its inputs from the environment:
#   RF_TOKEN, RF_FLAG (required)
#   RF_ENV, RF_ENABLED, RF_PERCENTAGE, RF_COHORTS, RF_API_URL (optional)
# RF_COHORTS is "given" when it is set, even to the empty string (which clears
# the list). The composite action passes "__rocketflag_unset__" for "not given".
# Writes enabled, trafficPercentage and changed to $GITHUB_OUTPUT.
set -euo pipefail

UNSET_SENTINEL="__rocketflag_unset__"

# Workflow commands: escape the characters that would end or corrupt one.
escape_cmd() {
  local s="$1"
  s="${s//'%'/'%25'}"
  s="${s//$'\r'/'%0D'}"
  s="${s//$'\n'/'%0A'}"
  printf '%s' "$s"
}

fail() {
  echo "::error::$(escape_cmd "$1")"
  exit 1
}

TOKEN="${RF_TOKEN:-}"
FLAG="${RF_FLAG:-}"
ENV_NAME="${RF_ENV:-}"
ENABLED="${RF_ENABLED:-}"
PERCENTAGE="${RF_PERCENTAGE:-}"
API_URL="${RF_API_URL:-https://api.rocketflag.app}"

# Never echo the token; mask it before anything else can print it.
if [ -n "$TOKEN" ]; then
  echo "::add-mask::$TOKEN"
fi

# jq is on GitHub-hosted runners. Install it elsewhere when we can, otherwise
# say so plainly.
ensure_jq() {
  command -v jq >/dev/null 2>&1 && return 0
  echo "jq not found; attempting to install it"
  local sudo_cmd=""
  if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then sudo_cmd="sudo"; fi
  if command -v apt-get >/dev/null 2>&1; then
    $sudo_cmd apt-get install -y jq >/dev/null 2>&1 || { $sudo_cmd apt-get update >/dev/null 2>&1 && $sudo_cmd apt-get install -y jq >/dev/null 2>&1; } || true
  elif command -v brew >/dev/null 2>&1; then
    brew install jq >/dev/null 2>&1 || true
  fi
  command -v jq >/dev/null 2>&1 || fail "jq is required by this action and could not be installed automatically. Install jq on the runner (for example with a step before this one) and try again."
}
ensure_jq
command -v curl >/dev/null 2>&1 || fail "curl is required by this action but was not found on the runner."

# ---- Validate inputs -------------------------------------------------------
[ -n "$TOKEN" ] || fail "The token input is required. Store a RocketFlag API token as a repository secret and pass it as token."
case "$TOKEN" in
  *[[:space:]\"\\]*) fail "The token input contains whitespace, quotes or backslashes, so it cannot be a RocketFlag token. Check the secret value." ;;
esac
[ -n "$FLAG" ] || fail "The flag input is required: set it to the flag id."

API_URL="${API_URL%/}"
case "$API_URL" in
  http://*|https://*) ;;
  *) fail "The api-url input must start with http:// or https://." ;;
esac

PATCH_ARGS=()   # jq arguments, built only from inputs that were given

if [ -n "$ENABLED" ]; then
  lowered="$(printf '%s' "$ENABLED" | tr '[:upper:]' '[:lower:]')"
  case "$lowered" in
    true|false) PATCH_ARGS+=(--argjson enabled "$lowered") ;;
    *) fail "The enabled input must be \"true\" or \"false\" (got \"$ENABLED\")." ;;
  esac
fi

if [ -n "$PERCENTAGE" ]; then
  if ! [[ "$PERCENTAGE" =~ ^[0-9]{1,3}$ ]] || [ "$((10#$PERCENTAGE))" -gt 100 ]; then
    fail "The percentage input must be a whole number between 0 and 100 (got \"$PERCENTAGE\")."
  fi
  PATCH_ARGS+=(--argjson trafficPercentage "$((10#$PERCENTAGE))")
fi

if [ "${RF_COHORTS+set}" = "set" ] && [ "${RF_COHORTS}" != "$UNSET_SENTINEL" ]; then
  cohorts_json="$(printf '%s' "$RF_COHORTS" | tr ',\r' '\n\n' \
    | jq -R -s '[split("\n")[] | gsub("^\\s+|\\s+$"; "") | select(length > 0)]')"
  PATCH_ARGS+=(--argjson cohorts "$cohorts_json")
fi

# ---- Build the merge patch from the given inputs only ----------------------
MODE="read"
BODY=""
if [ "${#PATCH_ARGS[@]}" -gt 0 ]; then
  MODE="write"
  BODY="$(jq -n -c "${PATCH_ARGS[@]}" '$ARGS.named')"
fi

# ---- Build the request -----------------------------------------------------
flag_enc="$(jq -rn --arg v "$FLAG" '$v | @uri')"
URL="${API_URL}/api/v1/flags/${flag_enc}"
if [ -n "$ENV_NAME" ]; then
  env_enc="$(jq -rn --arg v "$ENV_NAME" '$v | @uri')"
  URL="${URL}?env=${env_enc}"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
RESP="$WORK/response.json"

CURL_ARGS=(--silent --show-error --connect-timeout 10 --max-time 30
  --output "$RESP" --write-out '%{http_code}'
  -H "Accept: application/json")
if [ "$MODE" = "write" ]; then
  printf '%s' "$BODY" > "$WORK/body.json"
  CURL_ARGS+=(-X PATCH -H "Content-Type: application/json" --data-binary "@$WORK/body.json")
  echo "PATCH ${URL} ${BODY}"
else
  CURL_ARGS+=(-X GET)
  echo "GET ${URL}"
fi

# The Authorization header goes in through a curl config on stdin so the token
# never appears in the process list.
set +e
status="$(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" | curl -K - "${CURL_ARGS[@]}" "$URL")"
curl_rc=$?
set -e
if [ "$curl_rc" -ne 0 ]; then
  fail "Could not reach the RocketFlag API at ${API_URL} (curl exit ${curl_rc}). Check the api-url input and the runner's network access."
fi

# ---- Non-2xx: surface the error envelope ------------------------------------
case "$status" in
  2??) ;;
  *)
    err="" ; detail="" ; docs=""
    if [ -s "$RESP" ] && jq -e 'type == "object"' "$RESP" >/dev/null 2>&1; then
      err="$(jq -r '.error // ""' "$RESP")"
      detail="$(jq -r '.detail // ""' "$RESP")"
      docs="$(jq -r '.docs // ""' "$RESP")"
    fi
    [ -n "$err" ] || err="HTTP ${status}"
    msg="$err"
    [ -z "$detail" ] || msg="${msg}: ${detail}"
    [ -z "$docs" ] || msg="${msg} (${docs})"
    fail "$msg"
    ;;
esac

jq -e 'type == "object"' "$RESP" >/dev/null 2>&1 || fail "The RocketFlag API returned a success status but the body was not a JSON object."

# PATCH answers {changed, flag}; GET answers the flag itself.
if [ "$MODE" = "write" ]; then
  flag_json="$(jq -c '.flag' "$RESP")"
  changed="$(jq -r 'if .changed == true then "true" else "false" end' "$RESP")"
else
  flag_json="$(jq -c '.' "$RESP")"
  changed="false"
fi

# A group flag without env comes back as an environments map; the action
# exposes one environment's state, so ask for env rather than guess.
if [ "$(jq -r 'if (.environments // null) != null then "yes" else "no" end' <<<"$flag_json")" = "yes" ] && [ -z "$ENV_NAME" ]; then
  envs="$(jq -r '.environments | keys | join(", ")' <<<"$flag_json")"
  fail "Flag \"${FLAG}\" belongs to a project with several environments. Set the env input to one of: ${envs:-none listed}."
fi

enabled_out="$(jq -r 'if .enabled == null then "" else (.enabled | tostring) end' <<<"$flag_json")"
traffic_out="$(jq -r 'if .trafficPercentage == null then "" else (.trafficPercentage | tostring) end' <<<"$flag_json")"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "enabled=${enabled_out}"
    echo "trafficPercentage=${traffic_out}"
    echo "changed=${changed}"
  } >> "$GITHUB_OUTPUT"
fi

label="$FLAG"
[ -z "$ENV_NAME" ] || label="${FLAG} (${ENV_NAME})"
echo "Flag ${label}: enabled=${enabled_out} trafficPercentage=${traffic_out} changed=${changed}"
