#!/usr/bin/env bash
#
# Set, or reset, the upstream timeout of the APISIX services that belong to a FOLIO module.
#
# A module can have several services, one per version (mod-foo-1.0.0, mod-foo-2.0.0, ...). The timeout is set on
# the service, not on its routes: routes are many and shared by tenants. Only `upstream.timeout` is changed
# (PATCH), so nodes, scheme, retries and plugins are left as they are.
#
# Usage:
#   set-service-timeout.sh (--module NAME | --module-id ID) [--connect S] [--send S] [--read S] [--dry-run] [-v]
#   set-service-timeout.sh (--module NAME | --module-id ID) --reset [--dry-run] [-v]
#
# Options (environment variables are the defaults):
#   --module NAME            every version of a module: services named NAME-<digit>... (e.g. mod-foo)
#   --module-id ID           exactly one service, by its name (e.g. mod-foo-1.0.0)
#   --connect S --send S --read S
#                            timeouts in seconds (decimals allowed). A field that is not given keeps its stored
#                            value, or APISIX's default of 60 when none is stored (APISIX needs all three).
#   --reset                  remove the custom timeout, back to the APISIX default
#   --apisix-url URL         Admin API base URL (env APISIX_ADMIN_URL, default http://localhost:9180)
#   --apisix-key KEY         Admin API key (env APISIX_ADMIN_KEY, required). Prefer the env var: a flag is visible in ps.
#   --dry-run                report what would change, write nothing
#   -v, --verbose            log every Admin API call to stderr (the key is never logged)
#
# Output: one JSON line per matched service on stdout, with "result" set to unchanged, would-update, updated or
#         error. Progress and the summary go to stderr.
# Exit codes: 0 every matched service is in the desired state
#             1 no service matched, or at least one update failed
#             2 usage, configuration or connectivity problem
#
# Requires bash, curl and jq. It talks only to the Admin API over HTTP, so it runs on an ops host, in CI, or in the
# gateway container. Set CURL_OPTS for extra curl options, for example "--cacert /path/ca.pem" for HTTPS.
#
set -euo pipefail

PAGE_SIZE=500
DEFAULT_TIMEOUT=60

APISIX_URL="${APISIX_ADMIN_URL:-http://localhost:9180}"
APISIX_KEY="${APISIX_ADMIN_KEY:-}"
MODULE=""
MODULE_ID=""
CONNECT=""
SEND=""
READ=""
RESET=0
DRY_RUN=0
VERBOSE=0

API_STATUS=""
API_BODY=""

log()  { echo "[set-service-timeout] $*" >&2; }
vlog() { if [ "${VERBOSE}" -eq 1 ]; then log "$@"; fi; }
die()  { local code="$1"; shift; log "ERROR: $*"; exit "${code}"; }

usage() {
  cat <<'EOF'
Usage:
  set-service-timeout.sh (--module NAME | --module-id ID) [--connect S] [--send S] [--read S] [--dry-run] [-v]
  set-service-timeout.sh (--module NAME | --module-id ID) --reset [--dry-run] [-v]

Options: --module NAME, --module-id ID, --connect S, --send S, --read S (seconds), --reset,
         --apisix-url URL (env APISIX_ADMIN_URL), --apisix-key KEY (env APISIX_ADMIN_KEY),
         --dry-run, -v/--verbose, -h/--help
EOF
}

# Sends one Admin API request. Sets API_STATUS and API_BODY. Returns 1 when the server cannot be reached.
# The key goes to curl through a config read from stdin, so it never appears in the process list.
api() { # <method> <path> [json-body]
  local method="$1" path="$2" body="${3:-}" out
  local -a args=(-s -X "${method}" -H 'Accept: application/json' -w '\n%{http_code}' --connect-timeout 5 --max-time 30)
  if [ -n "${body}" ]; then
    args+=(-H 'Content-Type: application/json' --data "${body}")
  fi
  vlog "${method} ${path}"
  # CURL_OPTS is deliberately word-split: it holds plain curl options such as "--cacert /path/ca.pem".
  # shellcheck disable=SC2086
  out="$(printf 'header = "X-API-KEY: %s"\n' "${APISIX_KEY}" \
    | curl -K - "${args[@]}" ${CURL_OPTS:-} "${APISIX_URL%/}${path}")" || return 1
  API_STATUS="${out##*$'\n'}"
  API_BODY="${out%$'\n'*}"
}

# A timeout value must be a positive number of seconds.
valid_seconds() {
  [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]] && jq -en --argjson v "$1" '$v > 0' >/dev/null 2>&1
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --module|--module-id|--connect|--send|--read|--apisix-url|--apisix-key)
        [ $# -ge 2 ] || die 2 "$1 requires a value"
        case "$1" in
          --module) MODULE="$2" ;;
          --module-id) MODULE_ID="$2" ;;
          --connect) CONNECT="$2" ;;
          --send) SEND="$2" ;;
          --read) READ="$2" ;;
          --apisix-url) APISIX_URL="$2" ;;
          --apisix-key) APISIX_KEY="$2" ;;
        esac
        shift 2 ;;
      --reset) RESET=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      -v|--verbose) VERBOSE=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die 2 "unknown argument: $1 (see --help)" ;;
    esac
  done
}

validate() {
  # Tools first: the number check below uses jq, so a missing jq must not be reported as a bad timeout.
  command -v curl >/dev/null || die 2 "curl is required"
  command -v jq >/dev/null || die 2 "jq is required"
  if [ -n "${MODULE}" ] && [ -n "${MODULE_ID}" ]; then
    die 2 "use either --module or --module-id, not both"
  fi
  if [ -z "${MODULE}" ] && [ -z "${MODULE_ID}" ]; then
    die 2 "give --module NAME or --module-id ID"
  fi
  if [ "${RESET}" -eq 1 ] && { [ -n "${CONNECT}" ] || [ -n "${SEND}" ] || [ -n "${READ}" ]; }; then
    die 2 "--reset cannot be combined with --connect, --send or --read"
  fi
  if [ "${RESET}" -eq 0 ] && [ -z "${CONNECT}${SEND}${READ}" ]; then
    die 2 "nothing to do: give --connect, --send or --read, or --reset"
  fi
  if [ -n "${CONNECT}" ] && ! valid_seconds "${CONNECT}"; then
    die 2 "--connect must be a positive number of seconds, got '${CONNECT}'"
  fi
  if [ -n "${SEND}" ] && ! valid_seconds "${SEND}"; then
    die 2 "--send must be a positive number of seconds, got '${SEND}'"
  fi
  if [ -n "${READ}" ] && ! valid_seconds "${READ}"; then
    die 2 "--read must be a positive number of seconds, got '${READ}'"
  fi
  [ -n "${APISIX_KEY}" ] || die 2 "no Admin API key: set APISIX_ADMIN_KEY or pass --apisix-key"
}

check_admin_api() {
  api GET "/apisix/admin/services?page=1&page_size=10" \
    || die 2 "cannot reach the Admin API at ${APISIX_URL}"
  case "${API_STATUS}" in
    200) ;;
    401|403) die 2 "the Admin API rejected the key (HTTP ${API_STATUS})" ;;
    *) die 2 "unexpected HTTP ${API_STATUS} from the Admin API at ${APISIX_URL}" ;;
  esac
}

# Prints every service as one compact JSON object per line.
fetch_services() {
  local page=1 n
  while :; do
    api GET "/apisix/admin/services?page=${page}&page_size=${PAGE_SIZE}" \
      || die 2 "cannot reach the Admin API at ${APISIX_URL}"
    [ "${API_STATUS}" = "200" ] || die 2 "listing services failed (HTTP ${API_STATUS})"
    jq -c '.list[]? | .value' <<<"${API_BODY}"
    n="$(jq '.list | length' <<<"${API_BODY}")"
    if [ "${n}" -lt "${PAGE_SIZE}" ]; then
      break
    fi
    page=$((page + 1))
  done
}

# shellcheck disable=SC2016  # the jq program is single-quoted on purpose: $variables are jq's, not bash's
# Keeps the services that belong to the module (or the one with the given name) and computes the desired timeout.
# A service matches --module when its name is <module>-<digit>...; the digit check stops mod-foo matching mod-foo-bar.
# Output: {id, name, current, desired} per matched service. "current" equals "desired" when nothing must change.
PLAN_FILTER='
  def num($x): if $x == "" then null else ($x | tonumber) end;
  (.name // "") as $n
  | select(
      if $mid != "" then $n == $mid
      else ($n | startswith($mod + "-"))
           and (($n | .[($mod | length) + 1 : ($mod | length) + 2]) as $c | $c >= "0" and $c <= "9")
      end)
  | (.upstream.timeout // null) as $cur
  | {
      id: .id,
      name: $n,
      current: $cur,
      desired: (if $rst == "1" then null
                else {
                  connect: (num($tconn) // ($cur.connect // $dflt)),
                  send:    (num($tsend) // ($cur.send // $dflt)),
                  read:    (num($tread) // ($cur.read // $dflt))
                } end)
    }
'

plan_services() { # <all-services-jsonl>
  printf '%s\n' "$1" | jq -c \
    --argjson dflt "${DEFAULT_TIMEOUT}" \
    --arg mod "${MODULE}" --arg mid "${MODULE_ID}" --arg rst "${RESET}" \
    --arg tconn "${CONNECT}" --arg tsend "${SEND}" --arg tread "${READ}" \
    "${PLAN_FILTER}"
}

# Prints one result line: the planned record plus "result" (and "http" when a write was attempted).
emit() { # <record> <result> [http-status]
  jq -c --arg r "$2" --arg h "${3:-}" \
    '. + {result: $r} + (if $h == "" then {} else {http: ($h | tonumber)} end)' <<<"$1"
}

apply_plan() { # <plan-jsonl>
  local matched=0 updated=0 unchanged=0 failed=0
  local rec id body

  while IFS= read -r rec; do
    [ -n "${rec}" ] || continue
    matched=$((matched + 1))

    if jq -e '.current == .desired' >/dev/null <<<"${rec}"; then
      unchanged=$((unchanged + 1))
      emit "${rec}" unchanged
      continue
    fi

    if [ "${DRY_RUN}" -eq 1 ]; then
      updated=$((updated + 1))
      emit "${rec}" would-update
      continue
    fi

    id="$(jq -r '.id' <<<"${rec}" | tr -d '\r')"
    body="$(jq -c '{upstream: {timeout: .desired}}' <<<"${rec}")"
    if api PATCH "/apisix/admin/services/${id}" "${body}" \
      && { [ "${API_STATUS}" = "200" ] || [ "${API_STATUS}" = "201" ]; }; then
      updated=$((updated + 1))
      emit "${rec}" updated "${API_STATUS}"
    else
      failed=$((failed + 1))
      local status="${API_STATUS:-unreachable}"
      log "ERROR: PATCH ${id} failed (HTTP ${status}): ${API_BODY:-no response}"
      emit "${rec}" error "${API_STATUS:-}"
    fi
  done <<<"$1"

  local dry=""
  if [ "${DRY_RUN}" -eq 1 ]; then
    dry=" (dry run: nothing written; would-update counts the services that would change)"
  fi
  log "matched=${matched} updated=${updated} unchanged=${unchanged} failed=${failed}${dry}"

  if [ "${matched}" -eq 0 ]; then
    log "no service matched; the module name is the name without the version, for example mod-foo"
    return 1
  fi
  [ "${failed}" -eq 0 ]
}

main() {
  parse_args "$@"
  validate
  check_admin_api

  local all plan
  all="$(fetch_services)"
  plan="$(plan_services "${all}")"
  apply_plan "${plan}"
}

main "$@"
